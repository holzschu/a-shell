// SPDX-License-Identifier: 0BSD
#import "PaneWire.h"
#include "NativePane.h"
#import "ios_system.h"
#include <assert.h>
#include <dlfcn.h>
#include <fcntl.h>
#include <signal.h>
#include <poll.h>
#include <limits.h>
#include <termios.h>
#include <stdatomic.h>
#include <sys/socket.h>
#include <sys/wait.h>
#import <objc/runtime.h>
#include "ProcessGrantWire.h"

#ifdef NDEBUG
#error This fixture requires active assertions.
#endif

static dispatch_semaphore_t setupReady, setupContinue, setupTerminated;
static dispatch_semaphore_t directedSignalSubscribe;
static atomic_int directedSignalPoll;
typedef int (*SpawnWithSetup)(const char *const *, const char *, const char *const *,
                             const ashell_process_grant_slot *, size_t, int, int,
                             const uint32_t *, void **, int *);

static const uint32_t setupSignalWords[] = {0x40008201, 0x80012345, 0x0080ff02, 0xabcd0123};
static void verify_spawn_setup(int (*control)(int, int, int)) {
    assert(control && control(11, -1, 0) == -EINVAL);
    assert(control(11, 8, 0) == -EINVAL && control(11, 0, 1) == -EINVAL);
    for (int i = 0; i < 8; i++) {
        int expected = (setupSignalWords[i / 2] >> (16 * (i % 2))) & 0xffff;
        assert(control(11, i, 0) == expected);
    }
}
static dispatch_semaphore_t indexedEntry, indexedStart;
static BOOL stopTwice;

// The fixture keeps the worker in a dylib; the extension exports this in MAIN.
__attribute__((used, visibility("default"))) int ashell_run_indexed_wasmkit(int argc, char **argv) {
    void *worker = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOLOAD | RTLD_FIRST);
    assert(worker);
    int (*entry)(int, char **) = dlsym(worker, "ashell_run_indexed_wasmkit");
    assert(entry);
    if (argc == 4 && !strcmp(argv[2], "directed-signals")) {
        int (*control)(int, int, int) = dlsym(worker, "ashell_worker_process_control");
        assert(control);
        assert(dispatch_semaphore_wait(directedSignalSubscribe, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        int subscription = control(12, 0, 3);
        atomic_store(&directedSignalPoll, subscription);
        dispatch_semaphore_signal(setupReady);
        assert(dispatch_semaphore_wait(setupContinue, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        if (subscription) return 88;
        int row = atoi(argv[3]);
        assert(control(12, 1, 0) == -EINVAL && control(12, 0, 4) == -EINVAL);
        if (row == 0) assert(control(12, 0, 0) == 3); // The exec reset drains both pending bits.
        else assert(control(12, 0, 3) == (row == 3 ? 2 : row));
        assert(control(12, 0, 0) == 0);
        dispatch_semaphore_signal(setupReady);
        assert(dispatch_semaphore_wait(setupContinue, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        return 80 + row;
    }
    if (setupReady) {
        int (*control)(int, int, int) = dlsym(worker, "ashell_worker_process_control");
        verify_spawn_setup(control);
        if (control(AShellProcessGetPID, 0, 0) == control(AShellProcessGetSID, 0, 0)) {
            // Enter the new broker selector over the worker's reverse XPC connection.
            SpawnWithSetup submit = dlsym(worker, "ashell_worker_submit_indexed_spawn_with_setup");
            const char *args[] = {"wasmkit", "missing-name.wasm", NULL};
            const uint32_t invalidSetup[6] = {2, 1};
            int image = open(".", O_RDONLY | O_DIRECTORY);
            void *job = NULL;
            int pid = -1;
            assert(image >= 0 && submit && submit(args, "/", NULL, NULL, 0, -1, image, invalidSetup, &job, &pid) == EINVAL);
            assert(!job && pid == 0 && close(image) == 0);
        }
        dispatch_semaphore_signal(setupReady);
        assert(dispatch_semaphore_wait(setupContinue, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    }
    if (indexedEntry) {
        dispatch_semaphore_signal(indexedEntry);
        dispatch_semaphore_wait(indexedStart, DISPATCH_TIME_FOREVER);
        if (stopTwice) {
            // Hold the guest between checkpoints while the parent requests another stop.
            void (*checkpoint)(void) = dlsym(worker, "herdr_worker_guest_checkpoint");
            assert(checkpoint);
            checkpoint();
            dispatch_semaphore_signal(indexedEntry);
            dispatch_semaphore_wait(indexedStart, DISPATCH_TIME_FOREVER);
        }
    }
    return entry(argc, argv);
}

// Both connections use Foundation XPC. This Simulator fixture substitutes
// worker allocation, retirement, observer callbacks, and worker termination in fault rows.
// The reset row also substitutes the worker's completion descriptor.
// The command dictionary contains only the fixture; no UIKit alert should run.
void display_alert(NSString *title, NSString *message) { (void)title; (void)message; abort(); }
bool ashell_stock_ssh_enabled(void) { return false; }
int ashell_extension_capacity(void) { return 1; }

static NSXPCInterface *fixture_interface(Protocol *wire) {
    SEL indexed = wire == @protocol(AShellPaneWire)
        ? @selector(prepareIndexedWasmKitV1:arguments:descriptors:handles:image:continuation:cwd:home:documents:bookmarks:probe:env:cols:rows:tty:separateStderr:reply:)
        : @selector(prepareIndexedChildV1:arguments:descriptors:handles:image:continuation:cwd:env:cols:rows:tty:separateStderr:reply:);
    // The baseline dylib can supply the older runtime protocol metadata.
    if (!protocol_getMethodDescription(wire, indexed, YES, YES).name)
        return [NSXPCInterface interfaceWithProtocol:wire];
    return wire == @protocol(AShellPaneWire) ? ashell_pane_wire_interface() : ashell_spawn_broker_wire_interface();
}

static NSXPCListenerEndpoint *workerEndpoint;
static NSXPCConnection *workerConnection;
static atomic_uint workerDisconnects;
static atomic_uint workerObservations;
static void (^executorExit)(int);
static void (^beforeWorkerConnect)(void);
void ashell_extension_connect(const char *group, void (^reply)(NSXPCConnection *, NSError *)) {
    (void)group;
    void (^beforeConnect)(void) = beforeWorkerConnect;
    beforeWorkerConnect = nil;
    if (beforeConnect) beforeConnect();
    workerConnection = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
    workerConnection.exportedInterface = fixture_interface(@protocol(AShellSpawnBrokerWire));
    workerConnection.exportedObject = ashell_spawn_broker();
    reply(workerConnection, nil);
}
#ifdef ASHELL_LEGACY_OBSERVER
// The red host used a two-argument, void-return bridge to its pool.
void ashell_extension_observe(NSXPCConnection *connection, pid_t pid) {
    assert(connection && pid == getpid());
}
#else
int ashell_extension_observe(NSXPCConnection *connection, pid_t pid, void (^onExit)(int)) {
    atomic_fetch_add(&workerObservations, 1);
    if (!connection || pid != getpid() || pid != connection.processIdentifier) return ESRCH;
    executorExit = onExit;
    return 0;
}
#endif
void ashell_extension_disconnect(NSXPCConnection *connection) {
    atomic_fetch_add(&workerDisconnects, 1);
    [connection invalidate];
}

@interface EndpointDelegate : NSObject <NSXPCListenerDelegate>
@property(nonatomic, strong) id service;
@property(nonatomic) BOOL compilerWorker;
@property(nonatomic) Protocol *wire;
@end
@implementation EndpointDelegate
- (BOOL)listener:(NSXPCListener *)listener shouldAcceptNewConnection:(NSXPCConnection *)connection {
    (void)listener;
    connection.exportedInterface = fixture_interface(self.wire);
    if (self.compilerWorker) {
        NSObject<AShellSpawnBrokerWire> *(*factory)(NSXPCConnection *) =
            dlsym(RTLD_DEFAULT, "ashell_worker_spawn_broker");
        if (!factory) return NO;
        connection.exportedObject = factory(connection);
    } else {
        connection.exportedObject = self.service;
    }
    [connection resume];
    return YES;
}
@end

static NSXPCListener *listen_for_fixture(EndpointDelegate *delegate, id service, Protocol *wire) {
    delegate.service = service;
    delegate.wire = wire;
    NSXPCListener *listener = NSXPCListener.anonymousListener;
    listener.delegate = delegate;
    [listener resume];
    return listener;
}

static NSXPCConnection *connect_broker(NSXPCListener *listener) {
    NSXPCConnection *connection = [[NSXPCConnection alloc] initWithListenerEndpoint:listener.endpoint];
    connection.remoteObjectInterface = fixture_interface(@protocol(AShellSpawnBrokerWire));
    [connection resume];
    return connection;
}

// Fault the parent-to-broker transport's post-commit reply, not the worker.
@interface MissingCommittedPID : NSObject
@property(nonatomic, strong) NSObject<AShellSpawnBrokerWire> *broker;
@end
@implementation MissingCommittedPID
- (NSMethodSignature *)methodSignatureForSelector:(SEL)selector {
    return [super methodSignatureForSelector:selector] ?: [self.broker methodSignatureForSelector:selector];
}
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.broker respondsToSelector:selector];
}
- (void)forwardInvocation:(NSInvocation *)invocation {
    [invocation invokeWithTarget:self.broker];
}
- (void)childProcessIDV1:(NSUUID *)request reply:(void (^)(int))reply {
    [self.broker childProcessIDV1:request reply:^(int pid) {
        assert(pid > 0);
        reply(-EPIPE);
    }];
}
@end

static int check_indexed_sender(BOOL losePID, BOOL pollReceipt) {
    // Host and extension export the same command ABI in different products.
    // Resolve the extension's entry points explicitly in the co-process fixture.
    void *worker = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOLOAD | RTLD_FIRST);
    assert(worker);
    int (*submit)(const char *const *, const char *, const char *const *, const ashell_process_grant_slot *, size_t, int, int, int, void **, int *) = dlsym(worker, "ashell_worker_submit_indexed_fork");
    int (*reap)(void *, int *) = dlsym(worker, "ashell_worker_reap_indexed_fork");
    int (*pollExit)(void *, int *) = dlsym(worker, "ashell_worker_poll_indexed_fork");
    void (*release)(void *) = dlsym(worker, "ashell_worker_release_indexed_fork");
    dlclose(worker);
    if (!submit || !reap || !release) { puts("indexed worker sender unavailable"); return 87; }
    if (pollReceipt && !pollExit) { puts("indexed worker receipt poll unavailable"); return 109; }
    char cwd[PATH_MAX], imagePath[PATH_MAX], checkpointPath[PATH_MAX];
    const char *home = getenv("ASHELL_FIXTURE_HOME");
    assert(home && getcwd(cwd, sizeof(cwd)));
    assert((size_t)snprintf(imagePath, sizeof(imagePath), "%s/image.wasm", home) < sizeof(imagePath));
    assert((size_t)snprintf(checkpointPath, sizeof(checkpointPath), "%s/valid.asw", home) < sizeof(checkpointPath));
    int image = open(imagePath, O_RDONLY), checkpoint = open(checkpointPath, O_RDONLY), pipeFD[2];
    assert(image >= 0 && checkpoint >= 0 && pipe(pipeFD) == 0);
    ashell_process_grant_slot slot = {{pipeFD[1], 60, FD_CLOEXEC}, NULL};
    const char *args[] = {"wasmkit", "unavailable.wasm", NULL};
    void *job = NULL;
    int pid = 0, status = -1;
    int error = submit(args, cwd, NULL, &slot, 1, -1, image, checkpoint, &job, &pid);
    if (losePID && error == EPIPE) {
        puts("committed fork failed on PID reply");
        return 91;
    }
    if (error) fprintf(stderr, "indexed sender: %s (%d)\n", strerror(error), error);
    assert(!error && job && pid > 0);
    assert(close(image) == 0 && close(checkpoint) == 0 && close(pipeFD[1]) == 0);
    struct pollfd readEnd = {pipeFD[0], POLLIN, 0};
    char byte;
    assert(poll(&readEnd, 1, 2000) == 1 && read(pipeFD[0], &byte, 1) == 1 && byte == 'P');
    if (pollReceipt) {
        assert(pollExit(NULL, &status) == -EINVAL && pollExit(job, NULL) == -EINVAL);
        for (unsigned i = 0; i < 300 && !(error = pollExit(job, &status)); ++i) usleep(10000);
        assert(error == 1 && status == 110);
        status = -1;
        assert(pollExit(job, &status) == 1 && status == 110);
        status = -1;
        assert(reap(job, &status) == 1 && WIFEXITED(status) && WEXITSTATUS(status) == 110);
        status = -1;
        assert(pollExit(job, &status) == -ESRCH && status == -1);
        assert(reap(job, &status) == -ECHILD && status == -1);
        release(job);
        assert(poll(&readEnd, 1, 2000) == 1 && read(pipeFD[0], &byte, 1) == 0 && close(pipeFD[0]) == 0);
        return 0;
    }
    do {
        error = reap(job, &status);
        if (!error) usleep(10000);
    } while (!error);
    assert(error == 1 && WIFEXITED(status) && WEXITSTATUS(status) == 110);
    assert(reap(job, &status) == -ECHILD);
    release(job);
    assert(poll(&readEnd, 1, 2000) == 1 && read(pipeFD[0], &byte, 1) == 0 && close(pipeFD[0]) == 0);
    return 0;
}

static int check_directed_signals(NSString *cwd) {
    typedef int (*Spawn)(const char *const *, const char *, const char *const *,
                         const ashell_process_grant_slot *, size_t, int, int, void **, int *);
    Spawn submit = dlsym(RTLD_MAIN_ONLY, "ashell_worker_submit_indexed_spawn");
    int (*sendSignal)(void *, int) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_signal_indexed_fork");
    int (*reap)(void *, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_reap_indexed_fork");
    void (*release)(void *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_release_indexed_fork");
    assert(submit && sendSignal && reap && release);
    NSString *imagePath = [cwd.stringByDeletingLastPathComponent stringByAppendingPathComponent:@"image.wasm"];
    int image = open(imagePath.fileSystemRepresentation, O_RDONLY);
    int directory = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    assert(image >= 0 && directory >= 0);
    setupReady = dispatch_semaphore_create(0);
    setupContinue = dispatch_semaphore_create(0);
    directedSignalSubscribe = dispatch_semaphore_create(0);
    const char *rows[] = {"1", "2", "0", "3"};
    for (unsigned i = 0; i < sizeof(rows) / sizeof(*rows); i++) {
        const char *args[] = {"wasmkit", "image.wasm", "directed-signals", rows[i], NULL};
        void *job = NULL;
        int pid = -1;
        assert(submit(args, cwd.fileSystemRepresentation, NULL, NULL, 0, directory, image, &job, &pid) == 0);
        assert(job && pid > 0);
        // Spawn is already committed. The sender never waits for guest readiness.
        int earlyInterrupt = sendSignal(job, SIGINT);
        assert(sendSignal(job, 0) == 0);
        dispatch_semaphore_signal(directedSignalSubscribe);
        assert(dispatch_semaphore_wait(setupReady, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        int subscription = atomic_load(&directedSignalPoll);
        assert(earlyInterrupt == ENOTSUP);
        if (i == 0) puts("process-directed-signals-pre-subscription-enotsup");
        if (!subscription) {
            assert(sendSignal(job, 0) == 0);
            if (i == 0 || i == 2) assert(sendSignal(job, SIGINT) == 0 && sendSignal(job, SIGINT) == 0);
            if (i != 0) assert(sendSignal(job, SIGTERM) == 0);
        }
        dispatch_semaphore_signal(setupContinue);
        int status = -1, result = 0;
        if (!subscription) {
            assert(dispatch_semaphore_wait(setupReady, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
            assert(sendSignal(job, 0) == 0 && sendSignal(job, SIGINT) == ENOTSUP);
            if (i == 3) {
                // A queued TERM does not explain an executor death without raw status.
                assert(executorExit);
                executorExit(AShellExecutorDeathWithoutStatus);
                assert(reap(job, &status) == 1 && WIFSIGNALED(status) && WTERMSIG(status) == SIGKILL);
            }
            dispatch_semaphore_signal(setupContinue);
        }
        if (i != 3) {
            for (unsigned attempt = 0; attempt < 200 && result == 0; attempt++) {
                result = reap(job, &status);
                if (!result) usleep(10000);
            }
            assert(result == 1 && WIFEXITED(status));
        }
        if (!subscription) assert(sendSignal(job, 0) == ESRCH && sendSignal(job, SIGINT) == ESRCH);
        release(job);
        if (subscription) {
            fprintf(stderr, "directed signal poll unavailable: %d\n", subscription);
            return 88;
        }
        if (i != 3) assert(WEXITSTATUS(status) == 80 + atoi(rows[i]));
    }
    assert(close(image) == 0 && close(directory) == 0);
    return 0;
}

static int check_spawn_setup(NSString *cwd) {
    SpawnWithSetup submit = dlsym(RTLD_MAIN_ONLY, "ashell_worker_submit_indexed_spawn_with_setup");
    if (!submit) return 87;
    int (*control)(int, int, int) = dlsym(RTLD_MAIN_ONLY, "ashell_host_process_control");
    int (*sendSignal)(void *, int) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_signal_indexed_fork");
    int (*reap)(void *, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_reap_indexed_fork");
    void (*release)(void *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_release_indexed_fork");
    assert(control && sendSignal && reap && release);
    int parent = control(AShellProcessGetPID, 0, 0);
    int session = control(AShellProcessGetSID, 0, 0);
    int group = control(AShellProcessGetPGID, 0, 0);
    assert(parent > 0 && session > 0 && group > 0);
    for (int i = 0; i < 8; i++) assert(control(11, i, 0) == 0);

    NSString *home = cwd.stringByDeletingLastPathComponent;
    NSString *imagePath = [home stringByAppendingPathComponent:@"image.wasm"];
    NSString *workingPath = [home stringByAppendingPathComponent:@"grant-cwd"];
    int image = open(imagePath.fileSystemRepresentation, O_RDONLY);
    int directory = open(workingPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    assert(image >= 0 && directory >= 0 && unlink(imagePath.fileSystemRepresentation) == 0);
    NSString *homeEnv = [@"HOME=" stringByAppendingString:home];
    const char *env[] = {homeEnv.UTF8String, NULL};
    const char *args[] = {"wasmkit", "missing-name.wasm", "", "two words", NULL};
    uint32_t setup[6] = {0};
    memcpy(setup + 2, setupSignalWords, sizeof(setupSignalWords));
    setupReady = dispatch_semaphore_create(0);
    setupContinue = dispatch_semaphore_create(0);
    setupTerminated = dispatch_semaphore_create(0);

    int channel[2];
    assert(pipe(channel) == 0);
    ashell_process_grant_slot slot = {{channel[1], 60, 0}, NULL};
    void *job = &slot;
    int pid = -1;
    const char *path = cwd.fileSystemRepresentation;
    assert(submit(args, path, env, &slot, 1, directory, image, NULL, &job, &pid) == EINVAL);
    assert(!job && pid == 0);
    const uint32_t invalid[][2] = {{3, 0}, {0, 1}, {2, 1}, {1, UINT32_MAX}, {1, INT_MAX}};
    for (unsigned i = 0; i < sizeof(invalid) / sizeof(*invalid); i++) {
        setup[0] = invalid[i][0];
        setup[1] = invalid[i][1];
        assert(submit(args, path, env, &slot, 1, directory, image, setup, &job, &pid) ==
               (setup[1] == INT_MAX ? EPERM : EINVAL));
        assert(!job && pid == 0);
    }
    assert(close(channel[1]) == 0);
    char byte;
    assert(read(channel[0], &byte, 1) == 0 && close(channel[0]) == 0);

    const uint32_t valid[][2] = {{0, 0}, {1, 0}, {1, (uint32_t)group}, {2, 0}};
    for (unsigned i = 0; i < sizeof(valid) / sizeof(*valid); i++) {
        setup[0] = valid[i][0];
        setup[1] = valid[i][1];
        assert(pipe(channel) == 0);
        slot.descriptor.fd = channel[1];
        int error = submit(args, path, env, &slot, 1, directory, image, setup, &job, &pid);
        if (error) fprintf(stderr, "spawn setup %u: %s (%d)\n", i, strerror(error), error);
        assert(!error && job && pid > 0 && close(channel[1]) == 0);
        assert(dispatch_semaphore_wait(setupReady, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        assert(control(AShellProcessGetPGID, pid, 0) == (i == 1 || i == 3 ? pid : group));
        assert(control(AShellProcessGetSID, pid, 0) == (i == 3 ? pid : session));
        if (i == 3) {
            void *rejected = NULL;
            int rejectedPID = -1;
            setup[0] = 1;
            setup[1] = (uint32_t)pid;
            assert(submit(args, path, env, NULL, 0, directory, image, setup, &rejected, &rejectedPID) == EPERM);
            assert(!rejected && rejectedPID == 0);
            assert(sendSignal(job, 0) == 0 && sendSignal(job, SIGINT) == ENOTSUP);
            assert(sendSignal(job, SIGTERM) == 0);
            assert(dispatch_semaphore_wait(setupTerminated, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
        }
        dispatch_semaphore_signal(setupContinue);
        struct pollfd readEnd = {channel[0], POLLIN, 0};
        assert(poll(&readEnd, 1, 2000) == 1 && read(channel[0], &byte, 1) == 1 && byte == 'C');
        assert(poll(&readEnd, 1, 2000) == 1 && read(channel[0], &byte, 1) == 0 && close(channel[0]) == 0);
        int status = -1;
        for (unsigned attempt = 0; attempt < 200; attempt++) {
            error = reap(job, &status);
            if (error) break;
            usleep(10000);
        }
        assert(error == 1 && status == W_EXITCODE(37, 0));
        assert(reap(job, &status) == -ECHILD);
        release(job);
    }
    assert(control(AShellProcessGetSID, 0, 0) == session && control(AShellProcessGetPGID, 0, 0) == group);
    for (int i = 0; i < 8; i++) assert(control(11, i, 0) == 0);
    assert(close(image) == 0 && close(directory) == 0);
    return 0;
}

static int check_indexed_spawn(id<AShellSpawnBrokerWire> broker, NSString *home, NSString *cwd) {
    int (*submit)(const char *const *, const char *, const char *const *, const ashell_process_grant_slot *,
                  size_t, int, int, void **, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_submit_indexed_spawn");
    int (*submitFork)(const char *const *, const char *, const char *const *, const ashell_process_grant_slot *,
                      size_t, int, int, int, void **, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_submit_indexed_fork");
    int (*reap)(void *, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_reap_indexed_fork");
    void (*release)(void *) = dlsym(RTLD_MAIN_ONLY, "ashell_worker_release_indexed_fork");
    if (!submit) { puts("indexed spawn sender unavailable"); return 87; }
    assert(submitFork && reap && release);

    NSString *imagePath = [home stringByAppendingPathComponent:@"image.wasm"];
    NSString *workingPath = [home stringByAppendingPathComponent:@"grant-cwd"];
    NSString *checkpointPath = [home stringByAppendingPathComponent:@"bad.asw"];
    int image = open(imagePath.fileSystemRepresentation, O_RDONLY);
    int directory = open(workingPath.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    int malformed = open(checkpointPath.fileSystemRepresentation, O_RDONLY);
    int channel[2];
    assert(image >= 0 && directory >= 0 && malformed >= 0 && pipe(channel) == 0);
    // The guest argv[0] cannot resolve to the held image by name.
    assert(unlink(imagePath.fileSystemRepresentation) == 0);
    const char *args[] = {"wasmkit", "missing-name.wasm", "", "two words", NULL};
    NSString *homeEnv = [NSString stringWithFormat:@"HOME=%@", home];
    const char *env[] = {homeEnv.UTF8String, NULL};
    const ashell_process_grant_slot slot = {{channel[1], 60, 0}, NULL};
    void *job = NULL;
    int pid = -1;
    assert(submitFork(args, cwd.fileSystemRepresentation, env, &slot, 1, directory, image, -1, &job, &pid) == EBADF);
    assert(!job && pid == 0);
    assert(submitFork(args, cwd.fileSystemRepresentation, env, &slot, 1, directory, image, malformed, &job, &pid) == ENOEXEC);
    assert(!job && pid == 0 && close(malformed) == 0);

    __block int code = -1;
    NSData *metadata = nil;
    NSArray<NSFileHandle *> *handles = nil;
    assert(ashell_encode_exact_process_grant(&slot, 1, directory, &metadata, &handles) == 0);
    NSFileHandle *held = [[NSFileHandle alloc] initWithFileDescriptor:image closeOnDealloc:NO];
    [broker prepareIndexedChildV1:NSUUID.UUID arguments:@[@"wasmkit", @"missing-name.wasm"]
                      descriptors:metadata handles:handles image:held continuation:nil cwd:cwd env:@[homeEnv]
                             cols:80 rows:24 tty:NO separateStderr:NO
                            reply:^(int result, NSFileHandle *output, NSFileHandle *errors) {
        assert(!output && !errors);
        code = result;
    }];
    assert(code == EINVAL);
    for (NSFileHandle *handle in handles) [handle closeFile];

    int error = submit(args, cwd.fileSystemRepresentation, env, &slot, 1, directory, image, &job, &pid);
    if (error) fprintf(stderr, "indexed spawn: %s (%d)\n", strerror(error), error);
    assert(!error && job && pid > 0);
    assert(close(channel[1]) == 0);
    struct pollfd readEnd = {channel[0], POLLIN, 0};
    char byte;
    assert(poll(&readEnd, 1, 2000) == 1 && read(channel[0], &byte, 1) == 1 && byte == 'C');
    assert(poll(&readEnd, 1, 2000) == 1 && read(channel[0], &byte, 1) == 0 && close(channel[0]) == 0);
    int status = -1;
    for (unsigned attempt = 0; attempt < 200; attempt++) {
        error = reap(job, &status);
        if (error) break;
        usleep(10000);
    }
    assert(error == 1 && status == W_EXITCODE(37, 0));
    status = -1;
    assert(reap(job, &status) == -ECHILD && status == -1);
    release(job);
    // Release a parked spawn and observe its writer close without running the image.
    int parked[2];
    assert(pipe(parked) == 0);
    const ashell_process_grant_slot parkedSlot = {{parked[1], 60, 0}, NULL};
    assert(ashell_encode_exact_process_grant(&parkedSlot, 1, directory, &metadata, &handles) == 0);
    NSUUID *request = NSUUID.UUID;
    [broker prepareIndexedSpawnChildV1:request arguments:@[@"wasmkit", @"missing-name.wasm", @"", @"two words"]
                           descriptors:metadata handles:handles image:held cwd:cwd env:@[homeEnv]
                                  cols:80 rows:24 tty:NO separateStderr:NO
                                 reply:^(int result, NSFileHandle *output, NSFileHandle *errors) {
        assert(output && !errors);
        code = result;
    }];
    assert(code == 0 && close(parked[1]) == 0);
    for (NSFileHandle *handle in handles) [handle closeFile];
    struct pollfd parkedEnd = {parked[0], POLLIN, 0};
    assert(poll(&parkedEnd, 1, 100) == 0);
    [broker releaseChild:request.UUIDString];
    [broker reapChildV1:request reply:^(int result, int status) { code = result; }];
    assert(code == -ECHILD);
    assert(poll(&parkedEnd, 1, 2000) == 1 && read(parked[0], &byte, 1) == 0 && close(parked[0]) == 0);

    assert(close(image) == 0 && close(directory) == 0);
    puts("process-indexed-spawn-ok");
    return 0;
}

static int check_native_stock(NSString *cwd, BOOL shell, BOOL verifyMask) {
    int (*spawn)(const char *, int, const char *const *, const char *const *, const int *, void **, int *) =
        dlsym(RTLD_MAIN_ONLY, "ashell_wasi_spawn_stock");
    int (*reap)(void *, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_wasi_reap_stock");
    int (*signal)(void *, int) = dlsym(RTLD_MAIN_ONLY, "ashell_wasi_signal_stock");
    void (*release)(void *) = dlsym(RTLD_MAIN_ONLY, "ashell_wasi_release_stock");
    if (!spawn || !reap || !signal || !release) { puts("native stock sender unavailable"); return 87; }

    int directory = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    int input[2], output[2], errors[2];
    assert(directory >= 0 && pipe(input) == 0 && pipe(output) == 0 && pipe(errors) == 0);
    const int streams[] = {input[0], output[1], errors[1]};
    const char *catArgs[] = {"cat", "-", "two words; $HOME", NULL};
    const char *shellArgs[] = {"sh", "-c", "cat - 'two words; $HOME'", NULL};
    const char *const *args = shell ? shellArgs : catArgs;
    const char *env[] = {"ASHELL_NATIVE_STOCK=preserved", "COLUMNS=103", "LINES=41", NULL};
    void *receipt = NULL;
    int pid = -1;
    assert(spawn("absent-native-command", directory, args, env, streams, &receipt, &pid) == ENOENT);
    assert(!receipt && pid == 0);
    assert(spawn("/tmp/cat", directory, args, env, streams, &receipt, &pid) == ENOENT);
    assert(!receipt && pid == 0);
    const int badStreams[] = {input[1], output[1], errors[1]};
    assert(spawn("cat", directory, args, env, badStreams, &receipt, &pid) == EBADF);
    assert(!receipt && pid == 0);
    int error = spawn(args[0], directory, args, env, streams, &receipt, &pid);
    if (error) fprintf(stderr, "native stock spawn: %s (%d)\n", strerror(error), error);
    assert(!error && receipt && pid > 0);
    assert(signal(receipt, 0) == 0);
    assert(close(directory) == 0 && close(input[0]) == 0 && close(output[1]) == 0 && close(errors[1]) == 0);
    assert(write(input[1], "I", 1) == 1 && close(input[1]) == 0);
    char bytes[8];
    size_t count = 0;
    for (;;) {
        struct pollfd readable = {output[0], POLLIN, 0};
        assert(poll(&readable, 1, 2000) == 1 && count < sizeof(bytes));
        ssize_t size = read(output[0], bytes + count, sizeof(bytes) - count);
        assert(size >= 0);
        if (!size) break;
        count += (size_t)size;
    }
    assert(count == 2 && !memcmp(bytes, "IF", 2) && close(output[0]) == 0);
    struct pollfd stderrReady = {errors[0], POLLIN, 0};
    assert(poll(&stderrReady, 1, 2000) == 1 && read(errors[0], bytes, sizeof(bytes)) == 0 && close(errors[0]) == 0);
    int status = -1;
    for (unsigned attempt = 0; attempt < 200; attempt++) {
        error = reap(receipt, &status);
        if (error) break;
        usleep(10000);
    }
    assert(error == 1 && status == W_EXITCODE(0, 0));
    status = -1;
    assert(reap(receipt, &status) == -ECHILD && status == -1);
    release(receipt);
    // A second registered child proves the first receipt retired and the
    // exact environment and stderr reach the native entry.
    directory = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    assert(directory >= 0 && pipe(errors) == 0);
    int null = open("/dev/null", O_RDWR);
    assert(null >= 0);
    const int fixtureStreams[] = {null, null, errors[1]};
    const char *fixtureArgs[] = {"\xef\xbb\xbfliteral argv0", verifyMask ? "stock-mask" : "stock-env", NULL};
    receipt = NULL;
    assert(spawn("broker-admission-fixture", directory, fixtureArgs, env, fixtureStreams, &receipt, &pid) == 0);
    assert(receipt && pid > 0 && close(directory) == 0 && close(null) == 0 && close(errors[1]) == 0);
    stderrReady.fd = errors[0];
    assert(poll(&stderrReady, 1, 2000) == 1 && read(errors[0], bytes, sizeof(bytes)) == 1 && bytes[0] == 'E');
    assert(poll(&stderrReady, 1, 2000) == 1 && read(errors[0], bytes, sizeof(bytes)) == 0 && close(errors[0]) == 0);
    for (unsigned attempt = 0; attempt < 200; attempt++) {
        error = reap(receipt, &status);
        if (error) break;
        usleep(10000);
    }
    assert(error == 1 && status == W_EXITCODE(23, 0));
    release(receipt);
    puts(shell ? "process-native-stock-sh-ok" : "process-native-stock-ok");
    return 0;
}

static void make_cwd_marker(NSString *directory, NSString *marker) {
    assert(mkdir(directory.fileSystemRepresentation, 0700) == 0);
    assert([marker writeToFile:[directory stringByAppendingPathComponent:@"marker"] atomically:YES
                      encoding:NSUTF8StringEncoding error:NULL]);
}

static int check_native_renamed_cwd(NSString *cwd, BOOL renameWhileConnecting) {
    int (*spawn)(const char *, int, const char *const *, const char *const *, const int *, void **, int *) =
        dlsym(RTLD_MAIN_ONLY, "ashell_wasi_spawn_stock");
    int (*reap)(void *, int *) = dlsym(RTLD_MAIN_ONLY, "ashell_wasi_reap_stock");
    void (*release)(void *) = dlsym(RTLD_MAIN_ONLY, "ashell_wasi_release_stock");
    if (!spawn || !reap || !release) return 87;

    NSString *trial = [cwd stringByAppendingPathComponent:renameWhileConnecting ? @"rename-during" : @"rename-before"];
    assert(mkdir(trial.fileSystemRepresentation, 0700) == 0);
    NSString *original = [trial stringByAppendingPathComponent:@"held-original"];
    NSString *renamed = [trial stringByAppendingPathComponent:@"held-renamed"];
    NSString *moved = [trial stringByAppendingPathComponent:@"held-after-bookmark"];
    make_cwd_marker(original, @"H");
    int directory = open(original.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    assert(directory >= 0);
    assert(rename(original.fileSystemRepresentation, renamed.fileSystemRepresentation) == 0);
    make_cwd_marker(original, @"A");
    // Run after the host has made the cwd bookmark, before the worker gets it.
    if (renameWhileConnecting) beforeWorkerConnect = ^{
        assert(rename(renamed.fileSystemRepresentation, moved.fileSystemRepresentation) == 0);
        make_cwd_marker(renamed, @"B");
    };

    int output[2];
    int null = open("/dev/null", O_RDWR);
    assert(null >= 0 && pipe(output) == 0);
    const int streams[] = {null, output[1], null};
    const char *args[] = {"cat", "marker", NULL};
    void *receipt = NULL;
    int pid = -1;
    int error = spawn("cat", directory, args, NULL, streams, &receipt, &pid);
    assert(!beforeWorkerConnect);
    assert(close(directory) == 0 && close(null) == 0 && close(output[1]) == 0);

    struct pollfd readEnd = {output[0], POLLIN, 0};
    char byte;
    if (error) {
        assert(renameWhileConnecting && (error == ESTALE || error == ENOENT) && !receipt && pid == 0);
        puts(error == ESTALE ? "renamed cwd rejected before admission: ESTALE" : "renamed cwd rejected before admission: ENOENT");
    } else {
        assert(receipt && pid > 0);
        assert(poll(&readEnd, 1, 2000) == 1 && read(output[0], &byte, 1) == 1 && byte == 'H');
        int status = -1;
        for (unsigned attempt = 0; attempt < 200; attempt++) {
            error = reap(receipt, &status);
            if (error) break;
            usleep(10000);
        }
        assert(error == 1 && status == W_EXITCODE(0, 0));
        assert(reap(receipt, &status) == -ECHILD);
        release(receipt);
        puts("renamed cwd read from held directory");
    }
    assert(poll(&readEnd, 1, 2000) == 1 && read(output[0], &byte, 1) == 0 && close(output[0]) == 0);
    return 0;
}

// The fixture command and host share one process, so the hangup witness is a pipe.
static int hangupPipe[2] = {-1, -1};
static atomic_int hangups;
static void record_hangup(int signal) {
    (void)signal;
    atomic_fetch_add(&hangups, 1);
}
// Count hangup bytes that arrive within wait_ms; 0 reads only what is already there.
static unsigned count_hangups(int wait_ms) {
    unsigned count = 0;
    struct pollfd receipt = {.fd = hangupPipe[0], .events = POLLIN};
    for (;;) {
        int ready = poll(&receipt, 1, wait_ms);
        if (ready == -1 && errno == EINTR) continue;
        if (ready != 1) return count;
        char byte;
        assert(read(hangupPipe[0], &byte, 1) == 1 && byte == 'H');
        count++;
    }
}
static bool await_hangup_ready(void) {
    struct pollfd receipt = {.fd = hangupPipe[0], .events = POLLIN};
    int ready;
    do { ready = poll(&receipt, 1, 3000); } while (ready == -1 && errno == EINTR);
    char byte;
    return ready == 1 && read(hangupPipe[0], &byte, 1) == 1 && byte == 'R';
}

// Real pane close kills the worker process. With that substituted, retire the
// shared service's pane the same way before the next pane is admitted.
static void retire_fixture_pane(void) {
    NSXPCConnection *service = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
    service.remoteObjectInterface = ashell_pane_wire_interface();
    [service resume];
    id<AShellPaneWire> worker = [service synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
    [worker releasePane];
    // A reply on the same connection orders it after releasePane.
    [worker signalPaneV1:NSUUID.UUID signal:0 reply:^(int result) { assert(result == ESRCH); }];
    [service invalidate];
}

static int command_eof_fixture(void) {
    void *worker = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOLOAD | RTLD_FIRST);
    int (*begin)(FILE **, void **) = worker ? dlsym(worker, "ashell_pane_begin_foreground_input") : NULL;
    ssize_t (*checkedRead)(int, void *, size_t) = worker ? dlsym(worker, "ashell_command_terminal_read") : NULL;
    int (*promote)(FILE *) = worker ? dlsym(worker, "ashell_worker_promote_command_input") : NULL;
    int (*end)(void *) = worker ? dlsym(worker, "ashell_pane_end_foreground_input") : NULL;
    bool wasm = ios_getenv("ASHELL_FIXTURE_COMMAND_EOF_WASM") != NULL;
    bool afterEOF = ios_getenv("ASHELL_FIXTURE_COMMAND_AFTER_EOF") != NULL;
    FILE *input = thread_stdin;
    void *lease = NULL;
    int admission = begin && end ? begin(&input, &lease) : ENOSYS;
    if (admission || !lease) {
        fprintf(stderr, "foreground input: admission=%d lease=%d\n", admission, lease != NULL);
        return 111;
    }
    // Let the relay observe Ctrl-D on the stock pipe before entering the
    // interpreter, so the production promotion must preserve an earlier EOF.
    fputs("ready\n", thread_stdout);
    fflush(thread_stdout);
    if (promote || wasm) {
        struct pollfd legacy = {.fd = fileno(input), .events = POLLHUP};
        if (poll(&legacy, 1, 2000) != 1 || !(legacy.revents & POLLHUP) || (!wasm && promote(input))) {
            end(lease); return 119;
        }
    }
    if (wasm) {
        int (*run)(int, char **) = worker ? dlsym(worker, "ashell_run_foreground_wasmkit") : NULL;
        void *image = NULL;
        if (!run && !promote) {
            image = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL | RTLD_FIRST);
            if (image) run = dlsym(image, "wasmkit");
        }
        FILE *saved = thread_stdin;
        thread_stdin = input;
        char *arguments[] = {"wasmkit", "command-terminal-eof.wasm", NULL};
        int result = run ? run(2, arguments) : 117;
        thread_stdin = saved;
        if (image) dlclose(image);
        int error = end(lease);
        return result ? result : error ? 114 : 0;
    }
    int fd = fcntl(fileno(input), F_DUPFD_CLOEXEC, 0);
    if (fd < 0) { end(lease); return 117; }
    char byte = 0;
    if (checkedRead) {
        int unrelated[2];
        if (socketpair(AF_UNIX, SOCK_STREAM, 0, unrelated)) {
            close(fd); end(lease); return 117;
        }
        assert(write(unrelated[1], "U", 1) == 1);
        ssize_t disposition = checkedRead(unrelated[0], &byte, 1);
        bool preserved = disposition == -2 && read(unrelated[0], &byte, 1) == 1 && byte == 'U';
        int (*control)(int, int, int, struct termios *) = dlsym(worker, "ashell_worker_native_terminal_control");
        struct termios attributes;
        if (!control || control(fd, AShellTTYGetAttributes, 0, &attributes) != -ENOTTY ||
            control(fd, AShellTTYSetGroup, 1, NULL) != -ENOTTY) preserved = false;
        close(unrelated[0]); close(unrelated[1]);
        if (!preserved) { close(fd); end(lease); return 118; }
    }
    int status = 0;
    if (ios_getenv("ASHELL_FIXTURE_COMMAND_LINE_EOF")) {
        char line[8];
        ssize_t count = checkedRead ? checkedRead(fd, line, sizeof(line)) : read(fd, line, sizeof(line));
        if (count != 2 || memcmp(line, "x\n", 2)) status = 110;
        struct pollfd eof = {.fd = fd, .events = POLLIN};
        if (!status && poll(&eof, 1, 300) != 1) status = 120;
    }
    if (!status && (checkedRead ? checkedRead(fd, &byte, 1) : read(fd, &byte, 1)) != 0) status = 112;
    if (!status && afterEOF) {
        char line[8];
        ssize_t count = checkedRead ? checkedRead(fd, line, sizeof(line)) : read(fd, line, sizeof(line));
        if (count != 2 || memcmp(line, "x\n", 2)) status = 121;
    }
    if (!status && afterEOF && checkedRead) {
        int (*control)(int, int, struct termios *) = dlsym(worker, "ashell_worker_command_terminal_control");
        struct termios attrs;
        if (!control || control(AShellTTYGetAttributes, 0, &attrs)) status = 122;
        if (!status) {
            char record[8];
            if (checkedRead(fd, &byte, 1) != 1 || byte != 'a' ||
                checkedRead(fd, record, sizeof(record)) != 1 || record[0] != 'b' ||
                checkedRead(fd, record, sizeof(record)) != 2 || memcmp(record, "cd", 2)) status = 125;
        }
        if (!status) {
            // The queued 'z' and empty Ctrl-D were accepted before this change.
            attrs.c_cc[VEOF] = 'z';
            if (control(AShellTTYSetAttributes, TCSANOW, &attrs)) status = 122;
            char line[8];
            if (checkedRead(fd, line, sizeof(line)) != 2 || memcmp(line, "z\n", 2) ||
                checkedRead(fd, &byte, 1) != 0) status = 126;
            attrs.c_cc[VEOF] = 5;
            if (control(AShellTTYSetAttributes, TCSANOW, &attrs)) status = 122;
        }
        if (!status) {
            fputs("custom-eof\n", thread_stdout);
            fflush(thread_stdout);
            struct pollfd next = {.fd = fd, .events = POLLIN};
            if (poll(&next, 1, 2000) != 1 || checkedRead(fd, &byte, 1) != 0) status = 122;
            // Leave the second canonical EOF queued across the switch to raw input.
            if (poll(&next, 1, 2000) != 1) status = 127;
            attrs.c_lflag &= ~ICANON;
            if (control(AShellTTYSetAttributes, TCSANOW, &attrs)) status = 123;
        }
    }
    if (!status) {
        fputs("first-eof\n", thread_stdout);
        fflush(thread_stdout);
        ssize_t count = checkedRead ? checkedRead(fd, &byte, 1) : read(fd, &byte, 1);
        if (afterEOF) {
            if (count == -2) count = read(fd, &byte, 1);
            if (count != 1 || byte != 5) status = 128;
            count = checkedRead ? checkedRead(fd, &byte, 1) : read(fd, &byte, 1);
            if (count == -2) count = read(fd, &byte, 1);
        }
        if (count != 1) status = 113;
        else if (byte != 'R') status = 116;
    }
    close(fd);
    int error = end(lease);
    return status ? status : error ? 114 : 0;
}

static BOOL expect_terminal_line(int fd, const char *expected) {
    for (; *expected; expected++) {
        struct pollfd next = {.fd = fd, .events = POLLIN};
        char byte;
        if (poll(&next, 1, 3000) != 1 || read(fd, &byte, 1) != 1 || byte != *expected)
            return NO;
    }
    return YES;
}

static atomic_int writer = -1;
__attribute__((used, visibility("default"))) int broker_admission_fixture(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "directed-signals"))
        return check_directed_signals(NSFileManager.defaultManager.currentDirectoryPath);
    if (argc == 2 && !strcmp(argv[1], "spawn-setup"))
        return check_spawn_setup(NSFileManager.defaultManager.currentDirectoryPath);
    if (argc == 2 && !strcmp(argv[1], "scene-mask")) {
        int (*control)(int, int, int) = dlsym(RTLD_MAIN_ONLY, "ashell_host_process_control");
        assert(control);
        int mask = control(AShellProcessUmask, 1, 0);
        if (mask == -ENOTSUP) return 87;
        assert(mask == 0022);
        assert(control(6, 0, 0) == -ENOTSUP);
        assert(control(AShellProcessUmask, 0, 0077) == 0022);
        int status = check_native_stock(NSFileManager.defaultManager.currentDirectoryPath, NO, YES);
        assert(status == 0 && control(AShellProcessUmask, 1, 0) == 0077);
        return 0;
    }
    if (argc == 2 && (!strcmp(argv[1], "stock-env") || !strcmp(argv[1], "stock-mask"))) {
        if (!strcmp(argv[1], "stock-mask")) {
            int (*control)(int, int, int) = dlsym(RTLD_DEFAULT, "ashell_worker_process_control");
            assert(control && control(AShellProcessUmask, 1, 0) == 0077);
            assert(control(AShellProcessUmask, 0, 0002) == 0077);
        }
        const char *value = ios_getenv("ASHELL_NATIVE_STOCK");
        if (strcmp(argv[0], "\xef\xbb\xbfliteral argv0") || !value || strcmp(value, "preserved")) return 93;
        const char *columns = ios_getenv("COLUMNS");
        const char *lines = ios_getenv("LINES");
        if (!columns || strcmp(columns, "103") || !lines || strcmp(lines, "41")) return 93;
        if (fputc('E', thread_stderr) == EOF) return 94;
        return 23;
    }
    if (ios_getenv("ASHELL_FIXTURE_HANGUP")) {
        struct sigaction action = {.sa_handler = record_hangup};
        sigemptyset(&action.sa_mask);
        if (sigaction(SIGHUP, &action, NULL) || write(hangupPipe[1], "R", 1) != 1) return 97;
        if (strcmp(ios_getenv("ASHELL_FIXTURE_HANGUP"), "exit") == 0) return 0;
        if (strcmp(ios_getenv("ASHELL_FIXTURE_HANGUP"), "read") == 0) {
            // A terminal reader learns of the hangup from EINTR, so SIGHUP must reach this thread.
            char byte;
            ssize_t count = read(fileno(thread_stdin), &byte, 1);
            if (count != -1 || errno != EINTR || !atomic_load(&hangups)) return 85;
        }
        for (int i = 0; i < 500 && !atomic_load(&hangups); i++) usleep(10000);
        if (!atomic_load(&hangups)) return 86;
        // Like a real program, clean up outside the handler; close must allow time for it.
        struct timespec cleanup = {0, 50 * 1000 * 1000};
        nanosleep(&cleanup, NULL);
        return write(hangupPipe[1], "H", 1) == 1 ? 0 : 98;
    }
    if (ios_getenv("ASHELL_FIXTURE_HUP_MASK")) {
        sigset_t mask;
        assert(pthread_sigmask(0, NULL, &mask) == 0);
        return sigismember(&mask, SIGHUP) ? 84 : 0;
    }
    if (ios_getenv("ASHELL_FIXTURE_COMMAND_EOF")) return command_eof_fixture();
    if (ios_getenv("ASHELL_FIXTURE_COMMAND_TTY")) {
        void *framework = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL);
        if (!framework) { fprintf(stderr, "%s\n", dlerror()); return 105; }
        int (*run)(int, char **) = dlsym(framework, "wasmkit");
        if (!run || access("tty-redirection.wasm", R_OK)) return 106;
        char *guestArgs[] = {"wasmkit", "tty-redirection.wasm", NULL};
        return run(2, guestArgs);
    }
    if (ios_getenv("ASHELL_FIXTURE_TERMINAL")) {
        int (*control)(int, int, int, struct termios *) = dlsym(RTLD_DEFAULT, "ashell_worker_native_terminal_control");
        if (!control) return 94;
        struct termios attrs;
        int input = fileno(thread_stdin), output = fileno(thread_stdout);
        if (control(input, 0, 0, &attrs) || !(attrs.c_lflag & ICANON) || attrs.c_cc[VINTR] != 3) return 95;
        attrs.c_lflag &= ~ECHO;
        if (control(input, 1, TCSANOW, &attrs) || control(output, 0, 0, &attrs) || (attrs.c_lflag & ECHO)) return 96;
        if (!ios_getenv("ASHELL_FIXTURE_COMMAND_TERMINAL")) {
            void *worker = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOLOAD | RTLD_FIRST);
            assert(worker);
            int (*begin)(FILE **, void **) = dlsym(worker, "ashell_pane_begin_foreground_input");
            int (*end)(void *) = dlsym(worker, "ashell_pane_end_foreground_input");
            FILE *reader = thread_stdin;
            void *lease = NULL;
            assert(begin && end && !begin(&reader, &lease) && lease);
            for (int i = 0; i < 2; ++i) {
                if (i) {
                    attrs.c_lflag |= ECHO;
                    assert(!control(output, AShellTTYSetAttributes, TCSANOW, &attrs));
                }
                assert(write(output, "!", 1) == 1);
                assert(fgetc(reader) == (i ? 'Y' : 'X') && fgetc(reader) == '\n');
            }
            // Ordinary commands share the same logical terminal settings.
            struct termios changed = attrs;
            changed.c_lflag &= ~ECHO;
            changed.c_cc[VEOF] = 033;
            assert(!control(output, AShellTTYSetAttributes, TCSANOW, &changed));
            assert(write(output, "!", 1) == 1);
            struct pollfd next = {fileno(reader), POLLIN, 0};
            assert(poll(&next, 1, 2000) == 1 && fgetc(reader) == 'R');
            changed.c_lflag &= ~ICANON;
            assert(!control(output, AShellTTYSetAttributes, TCSANOW, &changed));
            assert(write(output, "!", 1) == 1);
            assert(poll(&next, 1, 2000) == 1 && fgetc(reader) == 033);
            assert(!control(output, AShellTTYSetAttributes, TCSANOW, &attrs));
            assert(!end(lease));
            dlclose(worker);
            assert(control(output, AShellTTYSetAttributes, TCSADRAIN, &attrs) == -ENOTSUP);
            assert(control(output, AShellTTYSetAttributes, TCSAFLUSH, &attrs) == -ENOTSUP);
            struct termios unsupported = attrs;
            unsupported.c_lflag &= ~(ISIG | ECHO);
            assert(control(output, AShellTTYSetAttributes, TCSANOW, &unsupported) == -ENOTSUP);
            unsupported = attrs;
            unsupported.c_cc[VINTR] = 7;
            assert(control(output, AShellTTYSetAttributes, TCSANOW, &unsupported) == -ENOTSUP);
            assert(!control(input, AShellTTYGetAttributes, 0, &unsupported));
            assert(unsupported.c_lflag == attrs.c_lflag && unsupported.c_cc[VINTR] == attrs.c_cc[VINTR]);
        }
        int unrelated[2];
        if (pipe(unrelated)) return 97;
        assert(control(unrelated[0], AShellTTYGetAttributes, 0, &attrs) == -ENOTTY);
        int status = 0;
        if (ios_getenv("ASHELL_FIXTURE_COMMAND_TERMINAL")) {
            int (*commandTTY)(int, int, struct termios *) = dlsym(RTLD_DEFAULT, "ashell_worker_command_terminal_control");
            if (!commandTTY) status = 99;
            else {
                FILE *savedInput = thread_stdin, *savedOutput = thread_stdout, *savedError = thread_stderr;
                FILE *pipeInput = fdopen(unrelated[0], "r");
                FILE *regular = tmpfile();
                assert(pipeInput && regular);
                thread_stdin = pipeInput;
                // Pending command input must survive every terminal operation.
                assert(fcntl(unrelated[0], F_SETFL, fcntl(unrelated[0], F_GETFL) | O_NONBLOCK) == 0);
                assert(write(unrelated[1], "P", 1) == 1);
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs) || (attrs.c_lflag & ECHO)) return 100;
                // Errors from the terminal operation itself are returned, not skipped.
                if (commandTTY(AShellTTYGetAttributes, 0, NULL) != -EFAULT ||
                    commandTTY(AShellTTYSetAttributes, 12345, &attrs) != -EINVAL ||
                    commandTTY(-1, 0, &attrs) != -EINVAL) return 104;
                struct termios unsupported = attrs;
                unsupported.c_cc[VINTR] = 7;
                unsupported.c_lflag |= ECHO;
                assert(commandTTY(AShellTTYSetAttributes, TCSANOW, &unsupported) == -ENOTSUP);
                assert(!commandTTY(AShellTTYGetAttributes, 0, &unsupported));
                assert(unsupported.c_cc[VINTR] == attrs.c_cc[VINTR] && unsupported.c_lflag == attrs.c_lflag);
                attrs.c_lflag |= ECHO;
                if (commandTTY(AShellTTYSetAttributes, TCSANOW, &attrs) || control(output, AShellTTYGetAttributes, 0, &attrs) ||
                    !(attrs.c_lflag & ECHO)) return 105;
                attrs.c_lflag &= ~ECHO;
                if (commandTTY(AShellTTYSetAttributes, TCSANOW, &attrs) || control(output, AShellTTYGetAttributes, 0, &attrs) ||
                    (attrs.c_lflag & ECHO)) return 105;
                char byte;
                if (read(unrelated[0], &byte, 1) != 1 || byte != 'P') return 109;
                assert(fcntl(unrelated[1], F_SETNOSIGPIPE, 1) == 0);
                thread_stdin = regular;
                assert(fclose(pipeInput) == 0);
                unrelated[0] = -1;
                if (write(unrelated[1], "X", 1) != -1 || errno != EPIPE) return 101;
                assert(control(fileno(regular), AShellTTYGetAttributes, 0, &attrs) == -ENOTTY);
                thread_stdout = regular; // stderr is still connected to the terminal.
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs)) return 102;
                thread_stderr = regular;
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs) != -ENOTTY) return 103;
                // A live terminal input still confers no authority.
                thread_stdin = savedInput;
                assert(control(fileno(savedInput), AShellTTYGetAttributes, 0, &attrs) == 0);
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs) != -ENOTTY) return 108;
                // Unregistered pipes pass the local check and are refused by the broker.
                int outputPipe[2], errorPipe[2];
                assert(pipe(outputPipe) == 0 && pipe(errorPipe) == 0);
                FILE *pipeOutput = fdopen(outputPipe[1], "w"), *pipeError = fdopen(errorPipe[1], "w");
                assert(pipeOutput && pipeError);
                thread_stdout = pipeOutput;
                thread_stderr = savedError;
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs)) return 106;
                thread_stderr = pipeError;
                if (commandTTY(AShellTTYGetAttributes, 0, &attrs) != -ENOTTY) return 107;
                thread_stdout = savedOutput;
                thread_stderr = savedError;
                assert(fclose(pipeOutput) == 0 && fclose(pipeError) == 0);
                assert(close(outputPipe[0]) == 0 && close(errorPipe[0]) == 0);
                assert(fclose(regular) == 0);
            }
        }
        if (unrelated[0] >= 0) close(unrelated[0]);
        close(unrelated[1]);
        return status;
    }
    if (ios_getenv("ASHELL_FIXTURE_NULL_DEVICE")) {
        int (*openNull)(int, int *) = dlsym(RTLD_DEFAULT, "herdr_worker_open_null_device");
        assert(openNull);
        int fd = 99;
        assert(openNull(O_RDONLY | O_APPEND, &fd) == EINVAL && fd == -1);
        const int modes[] = {O_RDONLY, O_WRONLY, O_RDWR};
        for (size_t i = 0; i < sizeof(modes) / sizeof(*modes); ++i) {
            int mode = modes[i];
            assert(openNull(mode, &fd) == 0 && fd >= 0);
            assert((fcntl(fd, F_GETFD) & FD_CLOEXEC) != 0);
            assert((fcntl(fd, F_GETFL) & O_ACCMODE) == mode);
            char byte = 'N';
            if (mode != O_WRONLY) assert(read(fd, &byte, 1) == 0 && byte == 'N');
            if (mode != O_RDONLY) assert(write(fd, &byte, 1) == 1);
            assert(close(fd) == 0);
        }
        if (ios_getenv("ASHELL_FIXTURE_NULL_GUEST")) {
            void *framework = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL);
            assert(framework);
            int (*run)(int, char **, int, const int *, const char *const *, size_t, int) =
                dlsym(framework, "wasmkit_with_exact_process_grant");
            char *guestArgs[] = {"wasmkit", "null-guest.wasm", NULL};
            int guest = open(guestArgs[1], O_RDONLY | O_CLOEXEC);
            assert(run && guest >= 0);
            assert(run(2, guestArgs, guest, NULL, NULL, 0, -1) == 0);
            assert(close(guest) == 0);
        }
    }
    int inherited = dup(fileno(thread_stdout));
    if (inherited < 0) return 90;
    atomic_store(&writer, inherited);
    int fd = open("worker-entered", O_WRONLY | O_CREAT | O_APPEND, 0600);
    if (fd < 0 || write(fd, "B", 1) != 1 || close(fd)) return 90;
    if (ios_getenv("ASHELL_FIXTURE_MASK")) {
        int (*control)(int, int, int) = dlsym(RTLD_DEFAULT, "ashell_worker_process_control");
        assert(control && control(AShellProcessUmask, 1, 0) == 0077);
        assert(control(AShellProcessUmask, 0, 0002) == 0077);
        assert(control(AShellProcessUmask, 1, 0) == 0002);
    }
    if (ios_getenv("ASHELL_FIXTURE_GROUPS")) {
        char byte;
        if (read(fileno(thread_stdin), &byte, 1) != 1) return 91;
        int (*control)(int, int, int) = dlsym(RTLD_DEFAULT, "ashell_worker_process_control");
        int (*terminal)(int, uint64_t, int) = dlsym(RTLD_DEFAULT, "ashell_worker_foreground_group");
        if (!control || !terminal) return 92;
        int pid = control(AShellProcessGetPID, 0, 0);
        if (pid <= 0 || control(AShellProcessGetPGID, 0, 0) != pid ||
            terminal(AShellTTYGetForegroundGroup, UINT64_C(0x100000003), 0) != pid ||
            control(AShellProcessSetSID, 0, 0) != -EPERM) return 93;
    }
    if (ios_getenv("ASHELL_FIXTURE_TRACKED_TTY")) {
        void *worker = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOLOAD | RTLD_FIRST);
        assert(worker);
        int (*begin)(FILE **, void **) = dlsym(worker, "ashell_pane_begin_foreground_input");
        int (*end)(void *) = dlsym(worker, "ashell_pane_end_foreground_input");
        FILE *reader = thread_stdin;
        void *lease = NULL;
        assert(begin && end && !begin(&reader, &lease) && lease);
        assert(write(fileno(thread_stdout), "!", 1) == 1);
        for (int i = 0; i < 2; ++i) assert(fgetc(reader) == 'Z' && fgetc(reader) == '\n');
        assert(!end(lease));
        dlclose(worker);
        assert(write(fileno(thread_stdout), ".", 1) == 1);
        return 3;
    }
    if (ios_getenv("ASHELL_FIXTURE_HOLD_EXIT")) {
        char byte;
        if (read(fileno(thread_stdin), &byte, 1) != 1) return 91;
    }
    return 3;
}

static id<AShellSpawnBrokerWire> broker_proxy(NSXPCConnection *connection) {
    return [connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {
        fprintf(stderr, "broker transport: %s\n", failure.localizedDescription.UTF8String);
        _Exit(89);
    }];
}

// The file exists between open and write. Wait for the worker's byte before
// simulating a disconnect or reporting that the command started.
static void wait_for_marker(NSString *path) {
    NSData *contents = nil;
    for (unsigned i = 0; i < 100; i++) {
        contents = [NSData dataWithContentsOfFile:path];
        if (contents.length) break;
        usleep(10000);
    }
    assert([contents isEqualToData:[NSData dataWithBytes:"B" length:1]]);
}

// Inject transport failure after forwarding the commit to the real worker.
@interface DropCommitReply : NSObject
@property(nonatomic, strong) NSObject<AShellPaneWire> *worker;
@property(nonatomic, copy) NSString *marker;
@property(nonatomic) BOOL passCommit;
@property(nonatomic) BOOL simulateSpawnSetupTermination;
@property(nonatomic) BOOL beforeClaim;
@property(nonatomic) BOOL afterClaim;
@property(nonatomic) BOOL invalidCompletion;
@property(nonatomic) BOOL wrongPeerPID;
@property(nonatomic) BOOL simulateExecutorDeath;
@property(nonatomic) BOOL deferExecutorStatus;
@property(nonatomic) BOOL deathAfterSignal;
@property(nonatomic, strong) dispatch_semaphore_t signalEntered;
@property(atomic, copy) void (^heldSignalReply)(int);
@property(nonatomic) BOOL resetCompletion;
@property(nonatomic) int executorStatus;
@end
@implementation DropCommitReply
- (BOOL)respondsToSelector:(SEL)selector {
    return [super respondsToSelector:selector] || [self.worker respondsToSelector:selector];
}
- (id)forwardingTargetForSelector:(SEL)selector {
    return [self.worker respondsToSelector:selector] ? self.worker : [super forwardingTargetForSelector:selector];
}
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply {
    [self.worker preparePaneV1:request command:command cwd:cwd home:home documents:documents bookmarks:bookmarks probe:probe env:env cols:cols rows:rows tty:tty separateStderr:separate stockSSH:stockSSH reply:^(int result, NSFileHandle *output, NSFileHandle *errors, int pid) {
        reply(result, output, errors, self.wrongPeerPID ? pid + 1 : pid);
    }];
}
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply {
    if (self.simulateSpawnSetupTermination && signal == SIGTERM) {
        // The real service validates the request. The fixture shares its
        // process with the executor, so substitute only the OS termination.
        [self.worker signalPaneV1:request signal:0 reply:^(int status) {
            if (!status) dispatch_semaphore_signal(setupTerminated);
            reply(status);
        }];
        return;
    }
    if (!self.signalEntered) { [self.worker signalPaneV1:request signal:signal reply:reply]; return; }
    assert(signal == SIGTERM);
    self.heldSignalReply = reply;
    dispatch_semaphore_signal(self.signalEntered);
}
- (void)terminate:(void (^)(void))reply {
    // Termination is the ExtensionFoundation boundary here: the service and
    // fixture share a process. releasePane still runs on the real service.
    reply();
}
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply {
    if (self.passCommit) {
        [self.worker commitTrackedPaneV1:request completion:writer reply:reply];
        return;
    }
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    assert(connection);
    if (self.beforeClaim) { [connection invalidate]; return; }
    if (self.afterClaim) {
        // Record permission over the real reverse wire, then drop the lease
        // without handing that permission to the parked runner.
        id<AShellSpawnBrokerWire> broker = [connection remoteObjectProxyWithErrorHandler:^(NSError *failure) { abort(); }];
        [broker claimPaneCommitV1:request reply:^(int result) {
            assert(result == 0);
            [connection invalidate];
        }];
        return;
    }
    if (self.invalidCompletion) {
        int fd = open("/dev/null", O_RDWR | O_CLOEXEC);
        assert(fd >= 0);
        NSFileHandle *device = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
        [self.worker commitTrackedPaneV1:request completion:device reply:reply];
        return;
    }
    NSFileHandle *completion = writer;
    NSFileHandle *discardedReader = nil;
    if (self.resetCompletion) {
        int endpoints[2];
        assert(socketpair(AF_UNIX, SOCK_DGRAM, 0, endpoints) == 0);
        completion = [[NSFileHandle alloc] initWithFileDescriptor:endpoints[1] closeOnDealloc:YES];
        discardedReader = [[NSFileHandle alloc] initWithFileDescriptor:endpoints[0] closeOnDealloc:YES];
    }
    [self.worker commitTrackedPaneV1:request completion:completion reply:^(int error) {
        if (discardedReader) {
            // Close the transported writer. The broker drops its own copy after commit returns.
            [writer closeFile];
            [discardedReader closeFile];
        }
        if (error) { reply(error); return; }
        wait_for_marker(self.marker);
        if (self.deathAfterSignal) { reply(0); return; }
        if (self.simulateExecutorDeath) {
            // The co-process fixture cannot kill just the worker. This does
            // not exercise the kqueue source in the host pool.
            assert(executorExit);
            if (!self.deferExecutorStatus) executorExit(self.executorStatus);
            [connection invalidate];
            return;
        }
        // Observe only from within the worker. No host poll has fetched exit.
        __block int done = 0;
        for (unsigned i = 0; i < 100 && !done; i++) {
            [self.worker poll:^(int result, int status) {
                assert(result >= 0);
                done = result;
                if (done) assert(status == 3);
            }];
            if (!done) usleep(10000);
        }
        assert(done == 1);
        [connection invalidate];
    }];
}
@end

static int broker_control(id<AShellSpawnBrokerWire> broker, int operation, int target, int value) {
    __block int result = -EPIPE;
    [broker processControlV1:operation target:target value:value reply:^(int status) { result = status; }];
    return result;
}

static int check_umask(id<AShellSpawnBrokerWire> parent, id<AShellSpawnBrokerWire> other, NSString *home, NSString *cwd) {
    int mask = broker_control(parent, AShellProcessUmask, 1, 0);
    if (mask == -EINVAL) { puts("logical umask unavailable"); return 87; }
    assert(mask == 0022 && broker_control(other, AShellProcessUmask, 1, 0) == 0022);
    NSString *beforePath = [cwd stringByAppendingPathComponent:@"before-mask"];
    int file = open(beforePath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0666);
    struct stat before, after;
    assert(file >= 0 && fstat(file, &before) == 0 && close(file) == 0);
    assert(broker_control(parent, 6, 0, 0) == -EINVAL);
    assert(broker_control(parent, AShellProcessUmask, 1, 1) == -EINVAL);
    assert(broker_control(parent, AShellProcessUmask, 2, 0) == -EINVAL);
    assert(broker_control(parent, AShellProcessUmask, -1, 0) == -EINVAL);
    assert(broker_control(parent, AShellProcessUmask, 1, 0) == 0022);
    assert(broker_control(parent, AShellProcessUmask, 0, -1) == 0022);
    assert(broker_control(parent, AShellProcessUmask, 1, 0) == 0777);
    NSString *afterPath = [cwd stringByAppendingPathComponent:@"after-mask"];
    file = open(afterPath.fileSystemRepresentation, O_WRONLY | O_CREAT | O_EXCL, 0666);
    assert(file >= 0 && fstat(file, &after) == 0 && close(file) == 0);
    assert((before.st_mode & 0777) == (after.st_mode & 0777));
    assert(broker_control(parent, AShellProcessUmask, 0, 010077) == 0777);

    NSUUID *request = NSUUID.UUID;
    __block int result = EPIPE;
    [parent prepareChildV1:request command:@"broker-admission-fixture" cwd:cwd
                         env:@[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_MASK=1"]
                        cols:80 rows:24 tty:NO separateStderr:NO reply:^(int status, NSFileHandle *stream, NSFileHandle *errors) {
        result = status;
        assert(stream && !errors);
    }];
    assert(result == 0);
    // The parked child has already inherited 0077.
    assert(broker_control(parent, AShellProcessUmask, 0, 0027) == 0077);
    [parent commitChildV1:request reply:^(int status) { result = status; }];
    assert(result == 0);
    for (unsigned attempt = 0; attempt < 200; attempt++) {
        [parent reapChildV1:request reply:^(int status, int waitStatus) {
            result = status;
            if (status == 1) assert(waitStatus == W_EXITCODE(3, 0));
        }];
        if (result) break;
        usleep(10000);
    }
    assert(result == 1);
    [parent releaseChild:request.UUIDString];
    assert(broker_control(parent, AShellProcessUmask, 1, 0) == 0027);
    assert(broker_control(other, AShellProcessUmask, 1, 0) == 0022);
    puts("process-broker-umask-ok");
    return 0;
}

static void check_groups(id<AShellSpawnBrokerWire> broker, id<AShellSpawnBrokerWire> foreign, NSString *home, NSString *cwd) {
    const uint64_t device = UINT64_C(0x100000003);
    __block int root, result, child;
    [broker processControlV1:AShellProcessGetPID target:0 value:0 reply:^(int status) { root = status; }];
    assert(root > 0);
    [broker foregroundGroupV1:AShellTTYGetForegroundGroup device:device group:0 reply:^(int status) { result = status; }];
    assert(result == root);
    [broker foregroundGroupV1:AShellTTYGetForegroundGroup device:3 group:0 reply:^(int status) { result = status; }];
    assert(result == -ENOTTY);
    NSUUID *request = NSUUID.UUID;
    __block NSFileHandle *output;
    [broker prepareChildV1:request command:@"broker-admission-fixture" cwd:cwd
                       env:@[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_GROUPS=1"]
                      cols:80 rows:24 tty:NO separateStderr:NO reply:^(int status, NSFileHandle *stream, NSFileHandle *errors) {
        result = status;
        output = stream;
    }];
    assert(result == 0 && output);
    [broker childProcessIDV1:request reply:^(int status) { result = status; }];
    assert(result == -ESRCH);
    [broker commitChildV1:request reply:^(int status) { result = status; }];
    assert(result == 0);
    [broker childProcessIDV1:request reply:^(int status) { child = status; }];
    assert(child > 0 && child != root);
    [broker processControlV1:AShellProcessGetPGID target:child value:0 reply:^(int status) { result = status; }];
    assert(result == root);
    [foreign processControlV1:AShellProcessGetSID target:child value:0 reply:^(int status) { result = status; }];
    assert(result == -ESRCH);
    [broker foregroundGroupV1:AShellTTYSetForegroundGroup device:device group:child reply:^(int status) { result = status; }];
    assert(result == -EPERM);
    [broker processControlV1:AShellProcessSetPGID target:child value:0 reply:^(int status) { result = status; }];
    assert(result == 0);
    [broker foregroundGroupV1:AShellTTYSetForegroundGroup device:device group:child reply:^(int status) { result = status; }];
    assert(result == 0);
    assert(write(output.fileDescriptor, "g", 1) == 1);
    for (unsigned i = 0; i < 200; i++) {
        [broker reapChildV1:request reply:^(int status, int waitStatus) {
            result = status;
            if (status == 1) assert(waitStatus == W_EXITCODE(3, 0));
        }];
        if (result != 0) break;
        usleep(10000);
    }
    assert(result == 1);
    [broker foregroundGroupV1:AShellTTYSetForegroundGroup device:device group:child reply:^(int status) { result = status; }];
    assert(result == -EPERM);
    [broker foregroundGroupV1:AShellTTYSetForegroundGroup device:device group:root reply:^(int status) { result = status; }];
    assert(result == 0);
    puts("process-broker-foreground-ok");
    fflush(stdout);
    _Exit(0);
}

static int job_event(id<AShellSpawnBrokerWire> broker, int pid, int flags) {
    __block int result = -EPIPE;
    [broker processControlV1:AShellProcessWaitJobEvent target:pid value:flags reply:^(int status) { result = status; }];
    return result;
}

enum { NoBrokerJobs, ConsumeStop, PeekStop, UnobservedStop, ConsumeTerminalStop };

static void check_indexed(id<AShellSpawnBrokerWire> broker, NSString *home, NSString *cwd, BOOL commit, int brokerJobs, BOOL aot, int refusal) {
    NSFileHandle *image = [NSFileHandle fileHandleForUpdatingAtPath:[home stringByAppendingPathComponent:@"image.wasm"]];
    NSFileHandle *continuation = [NSFileHandle fileHandleForUpdatingAtPath:[home stringByAppendingPathComponent:@"valid.asw"]];
    int channel[2];
    assert(image && continuation && pipe(channel) == 0);
    ashell_process_grant_slot slots[] = {
        {{STDIN_FILENO, 0, 0}, NULL}, {{STDOUT_FILENO, 1, 0}, NULL}, {{STDERR_FILENO, 2, 0}, NULL},
        {{channel[1], aot ? 6 : 60, FD_CLOEXEC}, NULL},
    };
    NSData *descriptors = nil;
    NSArray<NSFileHandle *> *handles = nil;
    assert(ashell_encode_exact_process_grant(aot ? slots : slots + 3, aot ? 4 : 1, -1, &descriptors, &handles) == 0);
    close(channel[1]);
    __block int code = -1, decision = -1, status = -1;
    NSUUID *request = NSUUID.UUID;
    NSArray *arguments = aot ? @[@"wasm-aot", @"-c", @"ignored on rewind"] : @[@"wasmkit", @"unavailable.wasm"];
    [broker prepareIndexedChildV1:request arguments:arguments descriptors:descriptors handles:handles image:image continuation:continuation cwd:cwd env:@[[NSString stringWithFormat:@"HOME=%@", home]] cols:80 rows:24 tty:NO separateStderr:NO reply:^(int result, NSFileHandle *output, NSFileHandle *errors) {
        code = result;
        if (!result) assert(output && !errors);
    }];
    if (refusal) {
        assert(code == refusal);
        for (NSFileHandle *handle in handles) [handle closeFile];
        [broker releaseChild:request.UUIDString];
        [broker childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
        assert(code == ESRCH && decision == 0);
        struct pollfd readable = {channel[0], POLLIN, 0};
        char byte;
        assert(poll(&readable, 1, 2000) == 1 && read(channel[0], &byte, 1) == 0 && close(channel[0]) == 0);
        puts("process-aot-indexed-refused-ok");
        return;
    }
    if (code) fprintf(stderr, "indexed prepare: %s (%d)\n", strerror(code), code);
    assert(code == 0);
    // Close the sender's duplicate so EOF observes worker grant lifetime.
    for (NSFileHandle *handle in handles) [handle closeFile];
    [broker childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
    assert(code == 0 && decision == AShellChildPrepared);
    struct pollfd readable = {channel[0], POLLIN, 0};
    assert(poll(&readable, 1, 500) == 0);
    assert(ftruncate(image.fileDescriptor, 0) == 0 && ftruncate(continuation.fileDescriptor, 0) == 0);
    [image closeFile];
    [continuation closeFile];
    if (commit) {
        [broker commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == 0);
        if (aot && indexedEntry) {
            assert(dispatch_semaphore_wait(indexedEntry, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            [broker signalChildV1:request signal:SIGSTOP reply:^(int result) { code = result; }];
            if (!code) {
                puts("checkpoint-free AOT accepted cooperative STOP");
                fflush(stdout);
                _Exit(79);
            }
            assert(code == ENOTSUP);
            dispatch_semaphore_signal(indexedStart);
        } else if (brokerJobs) {
            int stopSignal = brokerJobs == ConsumeTerminalStop ? SIGTSTP : SIGSTOP;
            assert(dispatch_semaphore_wait(indexedEntry, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            __block int pid = -1, parent = -1;
            [broker childProcessIDV1:request reply:^(int result) { pid = result; }];
            [broker processControlV1:AShellProcessGetPID target:0 value:0 reply:^(int result) { parent = result; }];
            assert(pid > 0 && parent > 0 && pid != parent);
            [broker signalChildV1:request signal:stopSignal reply:^(int result) { code = result; }];
            if (code == ENOTSUP) {
                puts(stopSignal == SIGTSTP ? "broker does not route cooperative TSTP" : "broker does not route cooperative STOP");
                fflush(stdout);
                _Exit(stopSignal == SIGTSTP ? 78 : 82);
            }
            assert(code == 0);
            assert(job_event(broker, pid, AShellJobStopped) == 0);
            assert(job_event(broker, parent, AShellJobStopped) == -ECHILD);
            assert(job_event(broker, pid, AShellJobPeek) == -EINVAL);
            // CONT before the guest enters its first checkpoint is not a job event.
            [broker signalChildV1:request signal:SIGCONT reply:^(int result) { code = result; }];
            assert(code == 0);
            assert(job_event(broker, pid, AShellJobStopped | AShellJobContinued) == 0);
            [broker signalChildV1:request signal:stopSignal reply:^(int result) { code = result; }];
            assert(code == 0);
            dispatch_semaphore_signal(indexedStart);
            __block int stopped = 0;
            for (unsigned i = 0; !stopped && i < 100; i++) {
                if (brokerJobs == UnobservedStop) {
                    // Witness parking at the owning worker endpoint without
                    // recording it in the broker's event state.
                    id<AShellPaneWire> owner = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
                    [owner guestJobControlV1:request signal:0 reply:^(int result, BOOL parked) {
                        assert(result == 0);
                        if (parked) stopped = W_STOPCODE(stopSignal);
                    }];
                } else stopped = job_event(broker, pid, AShellJobStopped | AShellJobPeek);
                if (!stopped) usleep(10000);
            }
            assert(stopped == W_STOPCODE(stopSignal));
            if (brokerJobs == ConsumeStop || brokerJobs == ConsumeTerminalStop) {
                assert(job_event(broker, pid, AShellJobContinued) == 0);
                assert(job_event(broker, pid, AShellJobStopped) == stopped);
                assert(job_event(broker, pid, AShellJobStopped) == 0);
            }
            assert(poll(&readable, 1, 100) == 0);
            [broker signalChildV1:request signal:SIGCONT reply:^(int result) { code = result; }];
            assert(code == 0);
            int afterResume = job_event(broker, pid, AShellJobStopped);
            if (afterResume == W_STOPCODE(stopSignal)) {
                puts("broker reported stale STOP after CONT");
                fflush(stdout);
                _Exit(81);
            }
            assert(afterResume == 0);
            if (stopTwice) {
                assert(dispatch_semaphore_wait(indexedEntry, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
                [broker signalChildV1:request signal:SIGSTOP reply:^(int result) { code = result; }];
                assert(code == 0);
                dispatch_semaphore_signal(indexedStart);
                int nextStop = 0;
                for (unsigned i = 0; !nextStop && i < 100; ++i) {
                    nextStop = job_event(broker, pid, AShellJobStopped);
                    if (!nextStop) usleep(10000);
                }
                assert(nextStop == W_STOPCODE(SIGSTOP));
                assert(job_event(broker, pid, AShellJobContinued) == 0);
                [broker signalChildV1:request signal:SIGCONT reply:^(int result) { code = result; }];
                assert(code == 0);
            }
            assert(job_event(broker, pid, AShellJobContinued | AShellJobPeek) == W_STOPCODE(SIGCONT));
            assert(job_event(broker, pid, AShellJobContinued) == W_STOPCODE(SIGCONT));
            assert(job_event(broker, pid, AShellJobContinued) == 0);
        } else if (indexedEntry) {
            assert(dispatch_semaphore_wait(indexedEntry, dispatch_time(DISPATCH_TIME_NOW, NSEC_PER_SEC)) == 0);
            id<AShellPaneWire> owner = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            [owner guestJobControlV1:request signal:SIGSTOP reply:^(int result, BOOL parked) {
                assert(result == 0 && !parked);
            }];
            dispatch_semaphore_signal(indexedStart);
            __block BOOL parked = NO;
            for (unsigned i = 0; !parked && i < 100; i++) {
                [owner guestJobControlV1:request signal:0 reply:^(int result, BOOL observed) {
                    assert(result == 0);
                    parked = observed;
                }];
                if (!parked) usleep(10000);
            }
            if (!parked) {
                puts("indexed guest did not reach a WASI checkpoint");
                fflush(stdout);
                _Exit(83);
            }
            assert(poll(&readable, 1, 100) == 0);
            [owner guestJobControlV1:request signal:SIGCONT reply:^(int result, BOOL wasParked) {
                assert(result == 0 && wasParked);
            }];
        }
        assert(poll(&readable, 1, 2000) == 1);
        char byte;
        assert(read(channel[0], &byte, 1) == 1 && byte == 'P');
        do {
            [broker reapChildV1:request reply:^(int result, int waitStatus) { code = result; status = waitStatus; }];
            if (!code) usleep(10000);
        } while (!code);
        assert(code == 1 && WIFEXITED(status) && WEXITSTATUS(status) == (aot ? 37 : 110));
        [broker reapChildV1:request reply:^(int result, int waitStatus) { code = result; }];
        assert(code == -ECHILD);
    }
    [broker releaseChild:request.UUIDString];
    [broker childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
    assert(code == ESRCH && decision == 0);
    char extra;
    assert(poll(&readable, 1, 2000) == 1 && (readable.revents & POLLHUP));
    assert(read(channel[0], &extra, 1) == 0 && close(channel[0]) == 0);
    if (!commit) {
        NSUUID *ordinary = NSUUID.UUID;
        [broker prepareChildV1:ordinary command:@"wasmkit-indexed-root" cwd:cwd env:@[[NSString stringWithFormat:@"HOME=%@", home]] cols:80 rows:24 tty:NO separateStderr:NO reply:^(int result, NSFileHandle *output, NSFileHandle *errors) {
            code = result;
            assert(output && !errors);
        }];
        assert(code == 0);
        [broker commitChildV1:ordinary reply:^(int result) { code = result; }];
        assert(code == 0);
        do {
            [broker reapChildV1:ordinary reply:^(int result, int waitStatus) { code = result; status = waitStatus; }];
            if (!code) usleep(10000);
        } while (!code);
        assert(code == 1 && WIFEXITED(status) && WEXITSTATUS(status) == 126);
        [broker releaseChild:ordinary.UUIDString];
    }
    puts(aot && indexedEntry ? "process-aot-cooperative-stop-refused-ok" : brokerJobs ? "process-indexed-broker-job-events-ok" : indexedEntry ? "process-indexed-guest-pause-ok" : aot ? (commit ? "process-aot-indexed-commit-ok" : "process-aot-indexed-release-ok") : (commit ? "process-indexed-commit-ok" : "process-indexed-release-ok"));
}

static int signalPipe[2];
static void record_termination(int signal) {
    int saved = errno;
    char byte = (char)signal;
    if (write(signalPipe[1], &byte, 1) != 1) _Exit(86);
    errno = saved;
}

static void verify_signal(id<AShellSpawnBrokerWire> broker, NSUUID *request) {
    __block int code = -1;
    [broker signalChildV1:request signal:SIGINT reply:^(int result) { code = result; }];
    assert(code == ENOTSUP);
    [broker signalChildV1:request signal:SIGTERM reply:^(int result) { code = result; }];
    assert(code == 0);
    struct pollfd receipt = {.fd = signalPipe[0], .events = POLLIN};
    int ready;
    do { ready = poll(&receipt, 1, 1000); } while (ready == -1 && errno == EINTR);
    char byte;
    assert(ready == 1 && read(signalPipe[0], &byte, 1) == 1 && byte == SIGTERM);
    [broker signalChildV1:request signal:0 reply:^(int result) { code = result; }];
    assert(code == 0);
}

static BOOL check_terminal_echo(int fd) {
    struct pollfd ready = {fd, POLLIN, 0};
    if (poll(&ready, 1, 0) <= 0 || !(ready.revents & POLLIN)) return NO;
    char marker;
    if (read(fd, &marker, 1) != 1) return NO;
    assert(marker == '!');
    assert(write(fd, "\003X\n", 3) == 3);
    // The next byte must be the second prompt, without echoing Ctrl-C or X.
    assert(read(fd, &marker, 1) == 1 && marker == '!');
    // The up arrow must not recall the hidden line after echo is restored.
    assert(write(fd, "\033[AY\n", 5) == 5);
    char echo[3];
    assert(recv(fd, echo, sizeof(echo), MSG_WAITALL) == sizeof(echo));
    assert(!memcmp(echo, "Y\r\n", sizeof(echo)));
    assert(read(fd, &marker, 1) == 1 && marker == '!');
    assert(write(fd, "R\033", 2) == 2);
    assert(read(fd, &marker, 1) == 1 && marker == '!');
    assert(write(fd, "\033", 1) == 1);
    return YES;
}

// Stand in for the external compiler. The broker, XPC transport and registered
// command runner are the same ones a Full worker uses for a Make recipe.
__attribute__((used, visibility("default"))) int compiler_fixture(int argc, char **argv) {
    if (argc != 4 || strcmp(argv[0], "cc") || strcmp(argv[1], "two words; $HOME | *") ||
        strcmp(argv[2], "") || fgetc(thread_stdin) != 'I') return 41;
    const char *profile = ios_getenv("ASHELL_POSIX_PROFILE");
    if (strcmp(profile ?: "", argv[3]) || access("recipe-input", F_OK)) return 42;
    fputs("output", thread_stdout);
    fputs("diagnostic", thread_stderr);
    return 23;
}

static int check_host_compiler(NSString *cwd) {
    NSObject<AShellSpawnBrokerWire> *broker = ashell_spawn_broker();
    if (![broker respondsToSelector:@selector(runHostCompilerV1:arguments:descriptors:handles:env:reply:)]) {
        puts("host compiler broker unavailable");
        return 87;
    }
    NSString *before = NSFileManager.defaultManager.currentDirectoryPath;
    int dir = open(cwd.fileSystemRepresentation, O_RDONLY | O_DIRECTORY);
    assert(dir >= 0);
    int input = openat(dir, "recipe-input", O_RDWR | O_CREAT | O_EXCL, 0600);
    int output = openat(dir, "stdout", O_RDWR | O_CREAT | O_EXCL, 0600);
    int diagnostic = openat(dir, "stderr", O_RDWR | O_CREAT | O_EXCL, 0600);
    assert(input >= 0 && output >= 0 && diagnostic >= 0);
    assert(write(input, "I", 1) == 1 && lseek(input, 0, SEEK_SET) == 0);
    ashell_process_grant_slot slots[] = {
        {{input, 0, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_READ}, NULL},
        {{output, 1, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
        {{diagnostic, 2, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
    };
    NSData *metadata;
    NSArray<NSFileHandle *> *handles;
    assert(!ashell_encode_exact_process_grant(slots, 3, dir, &metadata, &handles));
    EndpointDelegate *delegate __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
    NSXPCListener *listener = listen_for_fixture(delegate, broker, @protocol(AShellSpawnBrokerWire));
    NSXPCConnection *connection = connect_broker(listener);
    id<AShellSpawnBrokerWire> proxy = broker_proxy(connection);
    assert(!setenv("ASHELL_POSIX_PROFILE", "fork", 1));
    NSArray *args = @[@"cc", @"two words; $HOME | *", @"", @"spawn"];
    __block int error = -1, status = -1;
    void (^receive)(int, int) = ^(int result, int code) { error = result; status = code; };
    [proxy runHostCompilerV1:@"cc" arguments:args descriptors:metadata handles:handles env:@[] reply:receive];
    if (error != ESRCH) {
        fprintf(stderr, "unexpected unbound compiler result: %d\n", error);
        return 1;
    }
    [connection invalidate];
    delegate.compilerWorker = YES;
    connection = connect_broker(listener);
    proxy = broker_proxy(connection);
    [proxy runHostCompilerV1:@"sh" arguments:args descriptors:metadata handles:handles env:@[] reply:receive];
    assert(error == ENOENT);
    [proxy runHostCompilerV1:@"cc" arguments:args descriptors:metadata handles:handles env:@[@"HOME=/"] reply:receive];
    assert(error == EINVAL);
    for (int i = 0; i < 2; i++) {
        assert(lseek(input, 0, SEEK_SET) == 0);
        error = status = -1;
        if (i) args = @[@"cc", @"two words; $HOME | *", @"", @""];
        [proxy runHostCompilerV1:@"cc" arguments:args descriptors:metadata handles:handles
                             env:(i ? @[] : @[@"ASHELL_POSIX_PROFILE=spawn"]) reply:receive];
        assert(!error && status == 23);
        assert(!strcmp(getenv("ASHELL_POSIX_PROFILE"), "fork"));
        assert([before isEqualToString:NSFileManager.defaultManager.currentDirectoryPath]);
    }
    char bytes[32];
    assert(pread(output, bytes, sizeof(bytes), 0) == 12 && !memcmp(bytes, "outputoutput", 12));
    assert(pread(diagnostic, bytes, sizeof(bytes), 0) == 20 && !memcmp(bytes, "diagnosticdiagnostic", 20));
    close(input); close(output); close(diagnostic); close(dir);
    [connection invalidate];
    [listener invalidate];
    puts("process-host-compiler-ok");
    return 0;
}

static void deadline(int signal) { (void)signal; _Exit(124); }
int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc == 3 && !strcmp(argv[2], "host-compiler")) {
            signal(SIGALRM, deadline);
            alarm(12);
            joinMainThread = false;
            return check_host_compiler([@(argv[1]) stringByAppendingPathComponent:@"Documents"]);
        }
        BOOL pipeEOF = argc == 3 && strcmp(argv[2], "indexed-pipe-eof") == 0;
        BOOL readToEOF = argc == 3 && strcmp(argv[2], "indexed-native-pipe") == 0;
        BOOL sceneGroups = argc == 3 && strcmp(argv[2], "indexed-scene-groups") == 0;
        BOOL direct = argc == 3 && strcmp(argv[2], "scene-direct") == 0;
        BOOL nativeExec = direct || sceneGroups || pipeEOF || readToEOF || (argc == 3 && strcmp(argv[2], "indexed-native-exec") == 0);
        BOOL hostNull = argc == 3 && strcmp(argv[2], "aot-host-null") == 0;
        BOOL hostAOT = hostNull || (argc == 3 && strcmp(argv[2], "aot-host") == 0);
        BOOL losePID = argc == 3 && strcmp(argv[2], "indexed-sender-pid") == 0;
        BOOL indexedSpawn = argc == 3 && strcmp(argv[2], "indexed-spawn") == 0;
        BOOL sceneMask = argc == 3 && strcmp(argv[2], "scene-umask") == 0;
        BOOL brokerMask = argc == 3 && strcmp(argv[2], "umask") == 0;
        BOOL stockShell = argc == 3 && strcmp(argv[2], "native-stock-sh") == 0;
        BOOL stockRenamedCwd = argc == 3 && strcmp(argv[2], "native-stock-renamed-cwd") == 0;
        BOOL nativeStock = stockShell || stockRenamedCwd || (argc == 3 && strcmp(argv[2], "native-stock") == 0);
        BOOL pollReceipt = argc == 3 && strcmp(argv[2], "indexed-receipt-poll") == 0;
        BOOL indexedSender = nativeExec || losePID || pollReceipt || (argc == 3 && strcmp(argv[2], "indexed-sender") == 0);
        int brokerJobs = NoBrokerJobs;
        if (argc == 3 && strcmp(argv[2], "indexed-broker-jobs") == 0) brokerJobs = ConsumeStop;
        if (argc == 3 && strcmp(argv[2], "indexed-broker-peek") == 0) brokerJobs = PeekStop;
        if (argc == 3 && strcmp(argv[2], "indexed-broker-unobserved") == 0) brokerJobs = UnobservedStop;
        if (argc == 3 && strcmp(argv[2], "indexed-broker-tstp") == 0) brokerJobs = ConsumeTerminalStop;
        BOOL indexedPause = brokerJobs || (argc == 3 && strcmp(argv[2], "indexed-pause") == 0);
        BOOL indexedCommit = indexedPause || (argc == 3 && strcmp(argv[2], "indexed-commit") == 0);
        stopTwice = brokerJobs == ConsumeStop;
        if (indexedPause) {
            indexedEntry = dispatch_semaphore_create(0);
            indexedStart = dispatch_semaphore_create(0);
        }
        BOOL indexedRelease = argc == 3 && strcmp(argv[2], "indexed-release") == 0;
        bool commandWasmEOF = argc == 3 && strcmp(argv[2], "command-wasm-eof") == 0;
        bool commandLineEOF = argc == 3 && strcmp(argv[2], "command-line-eof") == 0;
        bool commandAfterEOF = argc == 3 && strcmp(argv[2], "command-after-eof") == 0;
        bool commandEOF = commandWasmEOF || commandLineEOF || commandAfterEOF || (argc == 3 && strcmp(argv[2], "command-eof") == 0);
        bool commandTTY = argc == 3 && strcmp(argv[2], "command-tty") == 0;
        bool hupMaskTTY = argc == 3 && strcmp(argv[2], "pane-hup-mask") == 0;
        bool hupMaskRedirected = argc == 3 && strcmp(argv[2], "redirected-hup-mask") == 0;
        bool paneHangup = argc == 3 && strcmp(argv[2], "pane-hangup") == 0;
        bool commandTerminal = argc == 3 && strcmp(argv[2], "command-terminal") == 0;
        bool logicalRoot = commandTerminal || (argc == 3 && strcmp(argv[2], "logical-root-terminal") == 0);
        BOOL aotPause = argc == 3 && strcmp(argv[2], "aot-indexed-pause-denied") == 0;
        if (aotPause) {
            indexedEntry = dispatch_semaphore_create(0);
            indexedStart = dispatch_semaphore_create(0);
        }
        BOOL aotCommit = aotPause || (argc == 3 && strcmp(argv[2], "aot-indexed-commit") == 0);
        BOOL aotRelease = argc == 3 && strcmp(argv[2], "aot-indexed-release") == 0;
        BOOL aotRefusal = argc == 3 && strcmp(argv[2], "aot-indexed-refused") == 0;
        BOOL aotUnavailable = argc == 3 && strcmp(argv[2], "aot-indexed-unavailable") == 0;
        BOOL aot = aotCommit || aotRelease || aotRefusal || aotUnavailable;
        bool nullDevice = argc == 3 && strcmp(argv[2], "null-device") == 0;
        bool legacy = argc == 3 && strcmp(argv[2], "legacy") == 0;
        bool groups = argc == 3 && strcmp(argv[2], "groups") == 0;
        bool dropWorkerReply = argc == 3 && strcmp(argv[2], "drop-worker-reply") == 0;
        bool dropBeforeClaim = argc == 3 && strcmp(argv[2], "drop-before-claim") == 0;
        bool dropAfterClaim = argc == 3 && strcmp(argv[2], "drop-after-claim") == 0;
        bool invalidCompletion = argc == 3 && strcmp(argv[2], "invalid-completion") == 0;
        bool wrongPeerPID = argc == 3 && strcmp(argv[2], "wrong-peer-pid") == 0;
        bool missingDeathStatus = argc == 3 && strcmp(argv[2], "death-unobserved-status") == 0;
        bool lateDeathStatus = argc == 3 && strcmp(argv[2], "death-late-status") == 0;
        bool observedAfterSignal = argc == 3 && strcmp(argv[2], "observed-death-after-signal") == 0;
        bool resetCompletion = argc == 3 && strcmp(argv[2], "death-reset-completion") == 0;
        bool probeTransportLoss = argc == 3 && strcmp(argv[2], "death-probe-transport") == 0;
        bool deathAfterSignal = resetCompletion || probeTransportLoss || observedAfterSignal || (argc == 3 && strcmp(argv[2], "death-after-signal") == 0);
        bool lostSignalReply = argc == 3 && strcmp(argv[2], "death-lost-signal-reply") == 0;
        bool pendingSignal = lostSignalReply || (argc == 3 && strcmp(argv[2], "death-pending-signal") == 0);
        bool simulateExecutorDeath = pendingSignal || deathAfterSignal || lateDeathStatus || missingDeathStatus || (argc == 3 && strcmp(argv[2], "executor-death") == 0);
        bool trackedSignal = argc == 3 && strcmp(argv[2], "tracked-signal") == 0;
        BOOL spawnSetup = argc == 3 && strcmp(argv[2], "spawn-setup") == 0;
        BOOL directedSignals = argc == 3 && strcmp(argv[2], "directed-signals") == 0;
        bool noTerminal = argc == 3 && strcmp(argv[2], "worker-endpoints-no-tty") == 0;
        bool workerEndpoints = noTerminal || (argc == 3 && strcmp(argv[2], "worker-endpoints") == 0);
        bool needsSignal = trackedSignal || deathAfterSignal || pendingSignal;
        assert(argc == 2 || directedSignals || spawnSetup || indexedSpawn || nativeStock || sceneMask || brokerMask || hostAOT || indexedSender || nullDevice || aot || indexedCommit || indexedRelease || groups || legacy || logicalRoot || commandTTY || commandEOF || hupMaskTTY || hupMaskRedirected || paneHangup || dropWorkerReply || dropBeforeClaim || dropAfterClaim || invalidCompletion || wrongPeerPID || simulateExecutorDeath || trackedSignal || workerEndpoints);
        if (needsSignal) {
            assert(pipe(signalPipe) == 0);
            struct sigaction handler = { .sa_handler = record_termination };
            sigemptyset(&handler.sa_mask);
            assert(sigaction(SIGTERM, &handler, NULL) == 0);
        }
        signal(SIGALRM, deadline);
        alarm(12);
        joinMainThread = false;
        NSString *home = @(argv[1]);
        NSString *cwd = [home stringByAppendingPathComponent:@"Documents"];
        NSString *marker = [cwd stringByAppendingPathComponent:@"worker-entered"];
        // Do not expose worker entry points to the host's RTLD_DEFAULT lookup.
        void *workerImage = dlopen("@rpath/libPreparedWorker.dylib", RTLD_NOW | (hostAOT || direct ? RTLD_LOCAL : RTLD_GLOBAL) | RTLD_FIRST);
        assert(workerImage);
        if (hupMaskTTY || hupMaskRedirected) {
            __typeof__(&ashell_worker_pane_prepare) prepare = dlsym(workerImage, "ashell_worker_pane_prepare");
            __typeof__(&ashell_worker_pane_commit) commit = dlsym(workerImage, "ashell_worker_pane_commit");
            __typeof__(&ashell_pane_poll) pollPane = dlsym(workerImage, "ashell_pane_poll");
            __typeof__(&ashell_pane_release) release = dlsym(workerImage, "ashell_pane_release");
            assert(prepare && commit && pollPane && release);
            sigset_t blocked, previous;
            sigemptyset(&blocked);
            sigaddset(&blocked, SIGHUP);
            assert(pthread_sigmask(SIG_BLOCK, &blocked, &previous) == 0);
            const char *env[] = {"ASHELL_FIXTURE_HUP_MASK=1", NULL};
            ashell_pane_options options = {.size = sizeof(options), .tty = hupMaskTTY};
            int fd = -1, status = -1, result;
            void *pane = NULL;
            assert(prepare("broker-admission-fixture", cwd.fileSystemRepresentation, 80, 24, env, &options, &fd, &pane) == 0);
            assert(pthread_sigmask(SIG_SETMASK, &previous, NULL) == 0);
            assert(commit(pane) == 0);
            while (!(result = pollPane(pane, &status))) usleep(10000);
            assert(result == 1);
            release(pane);
            assert(close(fd) == 0);
            if (status == 84) puts("native command inherited blocked SIGHUP");
            else if (!status) puts("logical pane command can receive SIGHUP");
            return status;
        }
        if (workerEndpoints && !dlsym(workerImage, "herdr_worker_guest_checkpoint")) {
            puts("worker terminal and pause endpoints unavailable");
            return 85;
        }
        NSObject<AShellPaneWire> *(*workerServiceEntry)(void) = dlsym(workerImage, "ashell_worker_service");
        assert(workerServiceEntry);
        NSObject<AShellPaneWire> *service = workerServiceEntry();
        id workerService = service;
        DropCommitReply *fault = nil;
        // Releasing a terminal pane terminates its extension. Here the worker
        // shares the test process, so use the same termination boundary as indexed guests.
        BOOL passCommit = directedSignals || spawnSetup || indexedSpawn || nativeStock || sceneMask || brokerMask || hostAOT || indexedSender || aot || indexedCommit || indexedRelease || workerEndpoints || logicalRoot || commandTTY || paneHangup;
        if (passCommit || dropWorkerReply || dropBeforeClaim || dropAfterClaim || invalidCompletion || wrongPeerPID || simulateExecutorDeath) {
            fault = [DropCommitReply new];
            fault.worker = service;
            fault.simulateSpawnSetupTermination = spawnSetup;
            fault.marker = marker;
            fault.passCommit = passCommit;
            fault.beforeClaim = dropBeforeClaim;
            fault.afterClaim = dropAfterClaim;
            fault.invalidCompletion = invalidCompletion;
            fault.wrongPeerPID = wrongPeerPID;
            fault.simulateExecutorDeath = simulateExecutorDeath;
            fault.deferExecutorStatus = lateDeathStatus;
            fault.deathAfterSignal = deathAfterSignal || pendingSignal;
            if (pendingSignal) fault.signalEntered = dispatch_semaphore_create(0);
            fault.resetCompletion = resetCompletion;
            fault.executorStatus = missingDeathStatus ? AShellExecutorDeathWithoutStatus : SIGKILL;
            workerService = fault;
        }
        EndpointDelegate *worker __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        NSXPCListener *workerListener __attribute__((objc_precise_lifetime)) = listen_for_fixture(worker, workerService, @protocol(AShellPaneWire));
        workerEndpoint = workerListener.endpoint;
        if (sceneMask || spawnSetup || directedSignals) {
            assert(chdir(cwd.fileSystemRepresentation) == 0);
            assert(setenv("HOME", home.fileSystemRepresentation, 1) == 0);
            initializeEnvironment();
            extern int ios_execv_async(const char *, char *const []);
            ios_switchSession("host-umask");
            ios_setContext("host-umask");
            ios_setStreams(stdin, stdout, stderr);
            char *args[] = {"broker-admission-fixture", directedSignals ? "directed-signals" : spawnSetup ? "spawn-setup" : "scene-mask", NULL};
            int pid = ios_fork();
            assert(pid > 0 && ios_execv_async(args[0], args) == 0);
            ios_waitpid(pid);
            int status = ios_getCommandStatus();
            ios_releaseThreadId(pid);
            if (status == 87) puts(spawnSetup ? "spawn setup sender unavailable" : "scene umask unavailable");
            if (!status) puts(directedSignals ? "process-directed-signals-ok" : spawnSetup ? "process-indexed-spawn-setup-ok" : "process-scene-umask-ok");
            return status;
        }
        if (nativeExec) {
            assert(chdir(cwd.fileSystemRepresentation) == 0);
            assert(setenv("HOME", home.fileSystemRepresentation, 1) == 0);
            initializeEnvironment();
            if (direct || sceneGroups) {
                extern int ios_execv_async(const char *, char *const []);
                ios_switchSession("host-command");
                ios_setContext("host-command");
                ios_setStreams(stdin, stdout, stderr);
                char *args[] = {"wasmkit", "image.wasm", direct ? "direct" : "groups", NULL};
                int pid = ios_fork();
                if (pid < 0 || ios_execv_async(args[0], args)) return 46;
                ios_waitpid(pid);
                int status = ios_getCommandStatus();
                if (direct) return status;
                if (status) { fprintf(stderr, "scene group status=%d\n", status); return 47; }
                puts("scene process group: PASS");
                return 0;
            }
            void *kit = dlopen("@rpath/WasmKitCommand.framework/WasmKitCommand", RTLD_NOW | RTLD_LOCAL);
            if (!kit) { fprintf(stderr, "%s\n", dlerror()); return 23; }
            int (*run)(int, char **, int, const int *, const char *const *, ptrdiff_t, int) =
                dlsym(kit, "wasmkit_with_exact_process_grant");
            assert(run);
            int image = open("../image.wasm", O_RDONLY), directory = open(".", O_RDONLY | O_DIRECTORY);
            int input = open("/dev/null", O_RDONLY), output[2];
            assert(image >= 0 && directory >= 0 && input >= 0 && pipe(output) == 0);
            const int records[] = {input, 0, 0, output[1], 1, 0, STDERR_FILENO, 2, 0};
            const char *labels[] = {NULL, NULL, NULL};
            char *mode = pipeEOF ? "pipe-eof" : (readToEOF ? "pipe" : NULL);
            char *guest[] = {"wasmkit", "image.wasm", mode, NULL};
            char **args = guest;
            const int *entries = records;
            const char *const *names = labels;
            __block int status = -1;
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            [NSThread detachNewThreadWithBlock:^{
                ios_switchSession("host-native-exec");
                ios_setStreams(stdin, stdout, stderr);
                thread_stdin = stdin;
                thread_stdout = stdout;
                thread_stderr = stderr;
                status = run(mode ? 3 : 2, args, image, entries, names, 3, directory);
                dispatch_semaphore_signal(finished);
            }];
            dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
            close(input);
            close(output[1]);
            close(directory);
            close(image);
            if (status) { fprintf(stderr, "guest status=%d\n", status); return 24; }
            if (pipeEOF) {
                close(output[0]);
                puts("indexed pipe EOF: PASS");
                return 0;
            }
            char bytes[40] = {0};
            assert(fcntl(output[0], F_SETFL, O_NONBLOCK) == 0);
            int n = (int)read(output[0], bytes, sizeof(bytes));
            if (n != 18 || memcmp(bytes, " two words; $HOME\n", 18)) {
                fprintf(stderr, "guest output length %d\n", n);
                return 25;
            }
            close(output[0]);
            puts("indexed native fork/exec/wait: PASS");
            return 0;
        }
        if (hostAOT) {
            assert(chdir(cwd.fileSystemRepresentation) == 0);
            assert(setenv("HOME", home.fileSystemRepresentation, 1) == 0);
            char session[] = "host-aot";
            FILE *output = tmpfile(), *errors = fopen("host-aot.stderr", "w+");
            assert(output && errors);
            ios_switchSession(session);
            ios_setStreams(stdin, output, errors);
            int pid = ios_fork();
            ios_setenv("HOME", home.fileSystemRepresentation, 1);
            // An asynchronous child initializes its stdin from /dev/null.
            // The fixed-device companion image must exercise that path.
            ios_system(hostNull
                ? "wasm-aot -c '(printf P; exit 37) & child=$!; wait \"$child\"; [ \"$?\" = 37 ] || exit 2'"
                : "wasm-aot -c '(printf P; exit 37); [ \"$?\" = 37 ]'");
            ios_waitpid(pid);
            int status = ios_getCommandStatus();
            ios_releaseThreadId(pid);
            rewind(output);
            rewind(errors);
            if (status) {
                fclose(output);
                fclose(errors);
                return status;
            }
            assert(fgetc(output) == 'P' && fgetc(output) == EOF && fgetc(errors) == EOF);
            fclose(output);
            fclose(errors);
            puts("process-host-aot-fork-ok");
            return 0;
        }
        EndpointDelegate *owned __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        EndpointDelegate *foreign __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
        NSObject<AShellSpawnBrokerWire> *broker = ashell_spawn_broker();
        if (!legacy && ![broker respondsToSelector:@selector(prepareChildV1:command:cwd:env:cols:rows:tty:separateStderr:reply:)]) {
            fputs("tracked worker admission unavailable\n", stderr);
            return 88;
        }
        if (groups && ![broker respondsToSelector:@selector(foregroundGroupV1:device:group:reply:)]) {
            fputs("logical foreground group broker unavailable\n", stderr);
            return 89;
        }
        if ((indexedCommit || indexedRelease) && ![broker respondsToSelector:@selector(prepareIndexedChildV1:arguments:descriptors:handles:image:continuation:cwd:env:cols:rows:tty:separateStderr:reply:)]) {
            fputs("indexed worker admission unavailable\n", stderr);
            return 87;
        }
        if (needsSignal && ![broker respondsToSelector:@selector(signalChildV1:signal:reply:)]) {
            fputs("tracked worker signal unavailable\n", stderr);
            return 87;
        }
        NSXPCListener *listener = listen_for_fixture(owned, broker, @protocol(AShellSpawnBrokerWire));
        NSXPCListener *other = listen_for_fixture(foreign, ashell_spawn_broker(), @protocol(AShellSpawnBrokerWire));
        NSUUID *request = NSUUID.UUID;
        NSXPCConnection *first = connect_broker(listener);
        id<AShellSpawnBrokerWire> initial = broker_proxy(first);
        if (nullDevice) {
            if (![broker respondsToSelector:@selector(openNullDeviceV1:reply:)]) {
                puts("lease null-device broker unavailable");
                return 86;
            }
            __block int status = -1;
            [initial openNullDeviceV1:O_RDONLY reply:^(int result, NSFileHandle *file) {
                assert(!file); status = result;
            }];
            assert(status == ESRCH);
        }
        if (indexedSender) {
            // Install the reverse broker connection without occupying the fixture's
            // one process-wide native pane slot. The actual child uses that slot.
            NSXPCConnection *parent __attribute__((objc_precise_lifetime)) = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
            parent.exportedInterface = fixture_interface(@protocol(AShellSpawnBrokerWire));
            MissingCommittedPID *fault = [MissingCommittedPID new];
            fault.broker = broker;
            parent.exportedObject = losePID ? fault : broker;
            parent.remoteObjectInterface = fixture_interface(@protocol(AShellPaneWire));
            [parent resume];
            __block int admission = -1;
            id<AShellPaneWire> proxy = [parent synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { admission = EPIPE; }];
            [proxy preparePaneV1:NSUUID.UUID command:@"broker-admission-fixture" cwd:nil home:nil documents:nil bookmarks:@[] probe:nil env:@[] cols:80 rows:24 tty:NO separateStderr:NO stockSSH:NO reply:^(int result, NSFileHandle *output, NSFileHandle *errors, int pid) { admission = result; }];
            assert(admission == EINVAL);
            assert(setenv("ASHELL_FIXTURE_HOME", home.fileSystemRepresentation, 1) == 0);
            assert(chdir(cwd.fileSystemRepresentation) == 0);
            int code = check_indexed_sender(losePID, pollReceipt);
            if (!code) puts(pollReceipt ? "process-indexed-receipt-poll-ok" : "process-indexed-sender-ok");
            return code;
        }
        if (indexedSpawn || nativeStock) {
            __block int status = -1;
            dispatch_semaphore_t finished = dispatch_semaphore_create(0);
            [NSThread detachNewThreadWithBlock:^{
                if (nativeStock) {
                    assert(setenv("HOME", home.fileSystemRepresentation, 1) == 0);
                    if (stockRenamedCwd) {
                        status = check_native_renamed_cwd(cwd, NO) ?: check_native_renamed_cwd(cwd, YES);
                        if (!status) puts("process-native-stock-renamed-cwd-ok");
                    } else status = check_native_stock(cwd, stockShell, NO);
                } else status = check_indexed_spawn(initial, home, cwd);
                dispatch_semaphore_signal(finished);
            }];
            dispatch_semaphore_wait(finished, DISPATCH_TIME_FOREVER);
            return status;
        }
        if (indexedCommit || indexedRelease || aot) {
            int refusal = aotUnavailable ? ENOTSUP : (aotRefusal ? ENOEXEC : 0);
            check_indexed(initial, home, cwd, indexedCommit || aotCommit, brokerJobs, aot, refusal);
            return 0;
        }
        if (brokerMask) {
            NSXPCConnection *connection __attribute__((objc_precise_lifetime)) = connect_broker(other);
            return check_umask(initial, broker_proxy(connection), home, cwd);
        }
        if (groups) {
            NSXPCConnection *connection __attribute__((objc_precise_lifetime)) = connect_broker(other);
            check_groups(initial, broker_proxy(connection), home, cwd);
        }
        __block int code = -1;
        __block int decision = -1;
        __block NSFileHandle *output;
        __block NSFileHandle *errors;
        if (paneHangup) {
            assert(pipe(hangupPipe) == 0);
            NSArray<NSString *> *hangupEnv = @[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_HANGUP=1"];
            NSArray<NSString *> *readerEnv = @[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_HANGUP=read"];
            __block NSString *child;
            // Each broker owns one logical terminal, so the release pass uses a second broker.
            NSXPCConnection *second __attribute__((objc_precise_lifetime)) = connect_broker(other);
            // Closing a logical terminal root hangs up its command before the worker is retired.
            for (int pass = 0; pass < 2; pass++) {
                id<AShellSpawnBrokerWire> root = pass == 0 ? initial : broker_proxy(second);
                atomic_store(&hangups, 0);
                child = nil;
                [root spawnChild:@"broker-admission-fixture" cwd:cwd env:readerEnv
                            cols:80 rows:24 tty:YES separateStderr:NO secretInput:nil reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result;
                    child = token;
                }];
                assert(code == 0 && child);
                if (!await_hangup_ready()) { puts("hangup fixture command did not start"); return 95; }
                if (pass == 0) {
                    [root cancelChild:child reply:^(int result) { code = result; }];
                    assert(code == 0);
                } else {
                    [root releaseChild:child];
                    // Messages on one connection are serial: this reply follows the release.
                    [root pollChild:child reply:^(int result, int value) { code = result; }];
                }
                unsigned during = count_hangups(0), late = count_hangups(500);
                if (pass == 0) [root releaseChild:child];
                retire_fixture_pane();
                if (during + late == 0) {
                    puts(pass == 0 ? "pane cancel did not hang up the logical terminal" : "pane release did not hang up the logical terminal");
                    return pass == 0 ? 87 : 90;
                }
                if (!during) { puts("pane close did not wait for hangup cleanup"); return 88; }
            }
            // A root whose command already exited has nothing to hang up.
            EndpointDelegate *exitedOwner __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
            NSXPCListener *exitedListener __attribute__((objc_precise_lifetime)) = listen_for_fixture(exitedOwner, ashell_spawn_broker(), @protocol(AShellSpawnBrokerWire));
            NSXPCConnection *third __attribute__((objc_precise_lifetime)) = connect_broker(exitedListener);
            id<AShellSpawnBrokerWire> exitedRoot = broker_proxy(third);
            atomic_store(&hangups, 0);
            [exitedRoot spawnChild:@"broker-admission-fixture" cwd:cwd env:@[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_HANGUP=exit"]
                              cols:80 rows:24 tty:YES separateStderr:NO secretInput:nil reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result;
                child = token;
            }];
            assert(code == 0 && child && await_hangup_ready());
            do {
                [exitedRoot pollChild:child reply:^(int result, int value) { code = result; }];
                if (!code) usleep(10000);
            } while (!code);
            assert(code == 1);
            [exitedRoot releaseChild:child];
            [exitedRoot pollChild:child reply:^(int result, int value) { code = result; }];
            usleep(200000);
            retire_fixture_pane();
            if (atomic_load(&hangups)) { puts("released exited pane with SIGHUP"); return 94; }
            // A redirected pane has no terminal to hang up, even for its owner.
            atomic_store(&hangups, 0);
            NSUUID *redirected = NSUUID.UUID;
            [initial prepareChildV1:redirected command:@"broker-admission-fixture" cwd:cwd env:hangupEnv
                               cols:80 rows:24 tty:NO separateStderr:YES reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) { code = result; }];
            assert(code == 0);
            // The broker opens a new worker connection for each pane; that connection owns it.
            id<AShellPaneWire> owner = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            [initial commitChildV1:redirected reply:^(int result) { code = result; }];
            assert(code == 0 && await_hangup_ready());
            [owner signalPaneV1:redirected signal:SIGHUP reply:^(int result) { code = result; }];
            if (code != ENOTTY || count_hangups(200)) { puts("redirected pane accepted SIGHUP"); return 93; }
            atomic_store(&hangups, 1); // Let the redirected command finish.
            do {
                [initial pollChild:redirected.UUIDString reply:^(int result, int value) { code = result; }];
                if (!code) usleep(10000);
            } while (!code);
            assert(code == 1);
            (void)count_hangups(0); // The released command's own cleanup byte.
            [initial releaseChild:redirected.UUIDString];
            retire_fixture_pane();
            // Only the connection that owns a terminal pane can hang it up.
            atomic_store(&hangups, 0);
            NSUUID *terminalChild = NSUUID.UUID;
            [initial prepareChildV1:terminalChild command:@"broker-admission-fixture" cwd:cwd env:hangupEnv
                               cols:80 rows:24 tty:YES separateStderr:NO reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) { code = result; }];
            assert(code == 0);
            owner = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            NSXPCConnection *foreignWorker = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
            foreignWorker.remoteObjectInterface = ashell_pane_wire_interface();
            [foreignWorker resume];
            id<AShellPaneWire> stranger = [foreignWorker synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            [owner copyLogicalTerminalV1:terminalChild reply:^(int result, NSFileHandle *input, NSFileHandle *out) { code = result; }];
            assert(code == 0);
            [initial commitChildV1:terminalChild reply:^(int result) { code = result; }];
            assert(code == 0 && await_hangup_ready());
            [stranger signalPaneV1:terminalChild signal:SIGHUP reply:^(int result) { code = result; }];
            if (code != ESRCH || count_hangups(200)) { puts("foreign connection hung up the pane"); return 91; }
            [owner signalPaneV1:terminalChild signal:SIGHUP reply:^(int result) { code = result; }];
            if (code || count_hangups(1000) != 1) { puts("owner could not hang up the logical terminal"); return 92; }
            [foreignWorker invalidate];
            [initial releaseChild:terminalChild.UUIDString];
            puts("process-pane-close-hangup-ok");
            return 0;
        }
        if (commandEOF) {
            __block NSString *child;
            __block NSFileHandle *terminal;
            NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithArray:@[[NSString stringWithFormat:@"HOME=%@", home], @"ASHELL_FIXTURE_COMMAND_EOF=1"]];
            if (commandWasmEOF) [environment addObject:@"ASHELL_FIXTURE_COMMAND_EOF_WASM=1"];
            if (commandLineEOF) [environment addObject:@"ASHELL_FIXTURE_COMMAND_LINE_EOF=1"];
            if (commandAfterEOF) [environment addObject:@"ASHELL_FIXTURE_COMMAND_AFTER_EOF=1"];
            [initial spawnChild:@"broker-admission-fixture" cwd:cwd env:environment
                cols:80 rows:24 tty:YES separateStderr:NO secretInput:nil
                reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                    code = result; child = token; terminal = stream;
                }];
            assert(code == 0 && child && terminal);
            int fd = terminal.fileDescriptor;
            int result = 0;
            if (!expect_terminal_line(fd, "ready\n")) result = 111;
            if (!result) {
                const char *input = commandLineEOF ? "x\n\004" : commandAfterEOF ? "\004y\177x\rab\004cd\004z\r\004" : "\004";
                const char *echo = commandLineEOF ? "x\r\n" : commandAfterEOF ? "y\033[1D\033[Kx\r\nabcdz\r\n" : "";
                assert(write(fd, input, strlen(input)) == (ssize_t)strlen(input));
                bool echoed = expect_terminal_line(fd, echo);
                if (echoed && commandAfterEOF && expect_terminal_line(fd, "custom-eof\n"))
                    assert(write(fd, "\005\005", 2) == 2);
                if (!echoed || !expect_terminal_line(fd, "first-eof\n")) {
                    __block int done = 0, status = 0;
                    for (unsigned i = 0; !done && i < 100; i++) {
                        [initial pollChild:child reply:^(int ready, int value) { done = ready; status = value; }];
                        if (!done) usleep(10000);
                    }
                    result = done == 1 && status ? status : 124;
                }
            }
            if (!result) {
                for (unsigned i = 0; !result && i < 10; i++) {
                    __block int ended;
                    [initial pollChild:child reply:^(int ready, int status) { ended = ready; }];
                    if (ended) result = 113;
                    else usleep(10000);
                }
                if (!result) {
                    assert(write(fd, commandAfterEOF ? "\005R" : "R\r", 2) == 2);
                }
            }
            if (!result) {
                __block int status = 0;
                for (unsigned i = 0; !code && i < 300; i++) {
                    [initial pollChild:child reply:^(int ready, int value) { code = ready; status = value; }];
                    if (!code) usleep(10000);
                }
                if (code != 1) result = 115;
                else result = status;
            }
            if (result == 112) puts("Ctrl-D did not end the first foreground read as EOF");
            if (result == 113) puts("Ctrl-D also ended the next foreground read");
            if (result == 116) puts("the next foreground read returned the wrong input");
            if (result == 120) puts("VEOF did not remain queued after the complete line");
            if (result == 121) puts("Enter after VEOF was not delivered as a complete line");
            if (!result) puts("process-worker-command-eof-ok");
            // This fixture embeds the worker in the observer process. Releasing
            // the pane triggers extension termination, which can mask the result.
            fflush(stdout);
            _Exit(result);
        }
        if (logicalRoot || commandTTY) {
            __block NSString *child;
            __block NSFileHandle *terminal;
            NSString *fixture = commandTTY ? @"ASHELL_FIXTURE_COMMAND_TTY=1" : @"ASHELL_FIXTURE_TERMINAL=1";
            NSMutableArray *env = [NSMutableArray arrayWithArray:@[[NSString stringWithFormat:@"HOME=%@", home], fixture]];
            if (commandTerminal) [env addObject:@"ASHELL_FIXTURE_COMMAND_TERMINAL=1"];
            [initial spawnChild:@"broker-admission-fixture" cwd:cwd env:env
                           cols:80 rows:24 tty:YES separateStderr:NO secretInput:nil reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result;
                child = token;
                terminal = stream;
                assert(result || (stream && !stderrStream));
            }];
            assert(code == 0 && child);
            NSData *expected = [@"tty\ntty\n" dataUsingEncoding:NSUTF8StringEncoding];
            NSMutableData *bytes = [NSMutableData data];
            BOOL inputSent = NO;
            BOOL echoed = NO;
            __block int status = 0;
            for (unsigned i = 0; !code && (!commandTTY || i < 300); ++i) {
                if (commandTTY && !inputSent) {
                    struct pollfd output = {.fd = terminal.fileDescriptor, .events = POLLIN};
                    if (poll(&output, 1, 0) > 0 && (output.revents & POLLIN)) {
                        char chunk[256];
                        ssize_t count = read(output.fd, chunk, sizeof(chunk));
                        if (count > 0) [bytes appendBytes:chunk length:(NSUInteger)count];
                    }
                    // Do not feed input to an already-failed baseline guest.
                    if ([bytes isEqualToData:expected]) {
                        [terminal writeData:[@"R\n" dataUsingEncoding:NSUTF8StringEncoding]];
                        inputSent = YES;
                    }
                }
                if (logicalRoot && !commandTerminal && !echoed) echoed = check_terminal_echo(terminal.fileDescriptor);
                [initial pollChild:child reply:^(int result, int value) { code = result; status = value; }];
                if (!code) usleep(10000);
            }
            if (!code) {
                [initial releaseChild:child];
                return 108;
            }
            assert(code == 1);
            if (commandTTY) {
                [bytes appendData:[terminal readDataToEndOfFile]];
                [initial releaseChild:child];
                if (status != 0) {
                    fprintf(stderr, "command tty guest exit %d: %.*s\n", status, (int)bytes.length, (const char *)bytes.bytes);
                    return status;
                }
                if (!inputSent || ![bytes isEqualToData:expected]) return 107;
                puts("process-worker-command-tty-ok");
                return 0;
            }
            if (status == 94) {
                [initial releaseChild:child];
                puts("worker has no authenticated logical terminal callback");
                return 80;
            }
            if (status == 99 && commandTerminal) {
                [initial releaseChild:child];
                puts("worker has no command terminal attachment callback");
                return 84;
            }
            if (commandTerminal && status >= 100 && status <= 109) {
                [initial releaseChild:child];
                const char *failures[] = {"terminal output did not supply command tty", "broker kept the pipe reader alive", "terminal stderr did not supply command tty", "command tty allowed with both outputs redirected", "command tty did not return terminal errors", "command tty attributes did not reach the terminal", "terminal stderr did not supply command tty behind an output pipe", "command tty allowed with both outputs on unregistered pipes", "live terminal input granted command tty", "command tty consumed pending command input"};
                puts(failures[status - 100]);
                return status;
            }
            if (!commandTerminal && !status) assert(echoed);
            if (status) fprintf(stderr, "logical terminal fixture exited %d\n", status);
            assert(status == 0);
            // Even a real descriptor from this pane is not enough on a foreign connection.
            EndpointDelegate *impostor __attribute__((objc_precise_lifetime)) = [EndpointDelegate new];
            NSXPCListener *wrongPeer = listen_for_fixture(impostor, workerConnection.exportedObject, @protocol(AShellSpawnBrokerWire));
            NSXPCConnection *foreignTerminal = connect_broker(wrongPeer);
            __block int rejected = EPIPE;
            [broker_proxy(foreignTerminal) streamTerminalV1:terminal operation:0 value:0 attributes:[NSData data] reply:^(int result, NSData *attributes) {
                rejected = result;
                assert(!attributes.length);
            }];
            assert(rejected == -ENOTTY);
            [foreignTerminal invalidate];
            [initial releaseChild:child];
            puts(commandTerminal ? "process-worker-command-terminal-ok" : "process-worker-logical-root-terminal-ok");
            return 0;
        }
        if (legacy) {
            [initial spawnChild:@"broker-admission-fixture" cwd:cwd env:@[[NSString stringWithFormat:@"HOME=%@", home]]
                           cols:80 rows:24 tty:NO separateStderr:YES secretInput:nil reply:^(int result, NSString *token, NSFileHandle *stream, NSFileHandle *stderrStream) {
                code = result; assert(token.length && stream && stderrStream);
            }];
            assert(code == 0);
            wait_for_marker(marker);
            const char *line = "process-broker-legacy-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        NSUUID *refused = NSUUID.UUID;
        NSString *missingHome = [home stringByAppendingPathComponent:@"missing-home"];
        [initial prepareChildV1:refused command:@"broker-admission-fixture" cwd:cwd
                            env:@[[NSString stringWithFormat:@"HOME=%@", missingHome]] cols:80 rows:24 tty:NO separateStderr:YES
                          reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; assert(!stream && !stderrStream);
        }];
        assert(code > 0 && code != EINPROGRESS);
        int refusal = code;
        [initial commitChildV1:refused reply:^(int result) { code = result; }];
        assert(code == refusal);
        [initial childAdmissionV1:refused reply:^(int result, int state) { code = result; decision = state; }];
        assert(code == refusal && decision == 0);
        [initial releaseChild:refused.UUIDString];
        assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
        NSMutableArray<NSString *> *environment = [NSMutableArray arrayWithObject:[NSString stringWithFormat:@"HOME=%@", home]];
        if (workerEndpoints && !noTerminal) [environment addObject:@"ASHELL_FIXTURE_TRACKED_TTY=1"];
        else if (simulateExecutorDeath || trackedSignal || workerEndpoints) [environment addObject:@"ASHELL_FIXTURE_HOLD_EXIT=1"];
        if (nullDevice) {
            [environment addObject:@"ASHELL_FIXTURE_NULL_DEVICE=1"];
            if ([[NSFileManager defaultManager] fileExistsAtPath:[cwd stringByAppendingPathComponent:@"null-guest.wasm"]])
                [environment addObject:@"ASHELL_FIXTURE_NULL_GUEST=1"];
        }
        [initial prepareChildV1:request command:@"broker-admission-fixture" cwd:cwd env:environment
                           cols:80 rows:24 tty:workerEndpoints && !noTerminal separateStderr:!workerEndpoints reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; output = stream; errors = stderrStream;
        }];
        if (workerEndpoints) {
            assert(code == 0 && output && !errors);
            id<AShellPaneWire> owner = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            if (noTerminal) {
                [owner copyLogicalTerminalV1:request reply:^(int result, NSFileHandle *input, NSFileHandle *out) {
                    code = result;
                    assert(!input && !out);
                }];
                [initial releaseChild:request.UUIDString];
                if (code != ENOTTY) {
                    puts("non-terminal pane did not report ENOTTY");
                    return 84;
                }
                puts("process-worker-notty-ok");
                return 0;
            }
            NSXPCConnection *foreignWorker = [[NSXPCConnection alloc] initWithListenerEndpoint:workerEndpoint];
            foreignWorker.remoteObjectInterface = ashell_pane_wire_interface();
            [foreignWorker resume];
            id<AShellPaneWire> stranger = [foreignWorker synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            [stranger copyLogicalTerminalV1:request reply:^(int result, NSFileHandle *input, NSFileHandle *out) {
                assert(result == ESRCH && !input && !out);
            }];
            [stranger guestJobControlV1:request signal:SIGSTOP reply:^(int result, BOOL parked) {
                assert(result == ESRCH && !parked);
            }];
            [owner copyLogicalTerminalV1:request reply:^(int result, NSFileHandle *input, NSFileHandle *out) {
                assert(result == 0 && input && out && input.fileDescriptor != out.fileDescriptor);
                assert(fcntl(input.fileDescriptor, F_GETFL) >= 0 && fcntl(out.fileDescriptor, F_GETFL) >= 0);
            }];
            [owner guestJobControlV1:request signal:SIGSTOP reply:^(int result, BOOL parked) {
                assert(result == EAGAIN && !parked);
            }];
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            [owner copyLogicalTerminalV1:request reply:^(int result, NSFileHandle *input, NSFileHandle *out) {
                assert(result == ESRCH && !input && !out);
            }];
            [owner guestJobControlV1:request signal:SIGSTOP reply:^(int result, BOOL parked) {
                assert(result == ENOTSUP && !parked);
            }];
            // A tracked TTY is cooked locally, without a registered root terminal.
            int stream = output.fileDescriptor;
            char prompt;
            assert(read(stream, &prompt, 1) == 1 && prompt == '!');
            assert(write(stream, "Z\n\033[A\n", 6) == 6);
            char line[3];
            assert(recv(stream, line, sizeof(line), MSG_WAITALL) == sizeof(line));
            assert(!memcmp(line, "Z\r\n", sizeof(line)));
            BOOL recalled = NO;
            while (read(stream, &prompt, 1) == 1 && prompt != '.') {
                if (prompt == 'Z') recalled = YES;
            }
            assert(recalled && prompt == '.');
            [foreignWorker invalidate];
            puts("process-worker-endpoint-scope-ok");
            fflush(stdout);
            _Exit(0);
        }
        if (wrongPeerPID) {
            assert(code == EPROTO && !output && !errors);
            assert(atomic_load(&workerObservations) == 0 && atomic_load(&workerDisconnects) >= 1);
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == EPROTO);
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            const char *line = "process-broker-peer-refusal-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        assert(code == 0 && output && errors);
        int fd = -1, err = -1;
        fd = fcntl(output.fileDescriptor, F_DUPFD_CLOEXEC, 0);
        err = fcntl(errors.fileDescriptor, F_DUPFD_CLOEXEC, 0);
        assert(fd >= 0 && err >= 0);
        [initial childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
        assert(code == 0 && decision == AShellChildPrepared);
        [initial prepareChildV1:request command:@"different-command" cwd:cwd env:@[] cols:80 rows:24 tty:NO separateStderr:YES
                         reply:^(int result, NSFileHandle *stream, NSFileHandle *stderrStream) {
            code = result; assert(!stream && !stderrStream);
        }];
        assert(code == EALREADY);
        assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);

        NSXPCConnection *outsider = connect_broker(other);
        [broker_proxy(outsider) commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == ESRCH);
        [initial claimPaneCommitV1:request reply:^(int result) { code = result; }];
        assert(code == ESRCH); // Knowing a request does not own the final hop.
        if (trackedSignal) {
            [initial signalChildV1:request signal:SIGTERM reply:^(int result) { code = result; }];
            assert(code == ESRCH); // Prepared is not committed.
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            [broker_proxy(outsider) signalChildV1:request signal:SIGTERM reply:^(int result) { code = result; }];
            assert(code == ESRCH);
            id<AShellPaneWire> workerProxy = [workerConnection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *error) { abort(); }];
            [workerProxy signalPaneV1:request signal:SIGINT reply:^(int result) { code = result; }];
            assert(code == ENOTSUP);
            verify_signal(initial, request);
            puts("process-broker-tracked-signal-ok");
            fflush(stdout);
            _Exit(0);
        }
        if (dropBeforeClaim || invalidCompletion) {
            int refusal = invalidCompletion ? EPROTO : EPIPE;
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == refusal && atomic_load(&workerDisconnects) >= 1);
            [first invalidate];
            NSXPCConnection *second = connect_broker(listener);
            id<AShellSpawnBrokerWire> recovered = broker_proxy(second);
            [recovered childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
            assert(code == refusal && decision == 0);
            [recovered reapChildV1:request reply:^(int result, int status) { code = result; }];
            assert(code == -ECHILD);
            assert(access(marker.fileSystemRepresentation, F_OK) == -1 && errno == ENOENT);
            close(fd); close(err);
            const char *line = "process-broker-preclaim-release-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        if (dropAfterClaim) {
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            [initial childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
            assert(code == 0 && decision == AShellChildCommitted);
            [initial reapChildV1:request reply:^(int result, int value) { code = result; assert(value == 0); }];
            assert(code == 0); // Permission and a dropped connection do not prove death.
            assert(executorExit);
            executorExit(AShellExecutorObservationExpired);
            __block int expiredStatus = -1;
            [initial reapChildV1:request reply:^(int result, int value) { code = result; expiredStatus = value; }];
            if (code != -EPIPE) fprintf(stderr, "wait after observation expiry: %d\n", code);
            assert(code == -EPIPE && expiredStatus == 0);
            if ([broker respondsToSelector:@selector(signalChildV1:signal:reply:)]) {
                [initial signalChildV1:request signal:0 reply:^(int result) { code = result; }];
                if (code != EPIPE) fprintf(stderr, "signal probe after expiry: %d\n", code);
                assert(code == EPIPE);
            }
            [initial reapChildV1:request reply:^(int result, int value) { code = result; }];
            assert(code == -EPIPE);
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            assert(access(marker.fileSystemRepresentation, F_OK) != 0 && errno == ENOENT);
            const char markerLine[] = "process-broker-claim-without-start-ok\n";
            assert(write(STDOUT_FILENO, markerLine, sizeof(markerLine) - 1) == sizeof(markerLine) - 1);
            _Exit(0);
        }
        if (dropWorkerReply || simulateExecutorDeath) {
            [initial commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            [first invalidate];
            NSXPCConnection *second = connect_broker(listener);
            id<AShellSpawnBrokerWire> recovered = broker_proxy(second);
            [recovered childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
            assert(code == 0 && decision == AShellChildCommitted);
            [recovered commitChildV1:request reply:^(int result) { code = result; }];
            assert(code == 0);
            struct pollfd pending = { .fd = fd, .events = POLLIN };
            assert(poll(&pending, 1, 0) == 0); // The extra writer still suppresses EOF.
            if (lateDeathStatus) {
                for (unsigned i = 0; i < 100 && !atomic_load(&workerDisconnects); i++) usleep(10000);
                assert(atomic_load(&workerDisconnects) > 0);
                [recovered reapChildV1:request reply:^(int result, int status) { code = result; }];
                assert(code == 0);
                executorExit(SIGKILL);
            }
            if (deathAfterSignal) {
                verify_signal(recovered, request);
                [workerConnection invalidate];
                if (probeTransportLoss) {
                    for (unsigned i = 0; i < 100 && !atomic_load(&workerDisconnects); i++) usleep(10000);
                    assert(atomic_load(&workerDisconnects) > 0);
                    [recovered signalChildV1:request signal:0 reply:^(int result) { code = result; }];
                    if (code != EPIPE) fprintf(stderr, "signal probe after transport loss: %d\n", code);
                    assert(code == EPIPE);
                }
                [recovered reapChildV1:request reply:^(int result, int status) { code = result; assert(status == 0); }];
                if (code != 0) fprintf(stderr, "wait before death: %d\n", code);
                assert(code == 0);
                executorExit(observedAfterSignal ? SIGKILL : AShellExecutorDeathWithoutStatus);
            }
            if (pendingSignal) {
                dispatch_semaphore_t done = dispatch_semaphore_create(0);
                dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
                    [recovered signalChildV1:request signal:SIGTERM reply:^(int result) {
                        assert(result == (lostSignalReply ? EPIPE : 0));
                        dispatch_semaphore_signal(done);
                    }];
                });
                assert(dispatch_semaphore_wait(fault.signalEntered, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
                assert(executorExit);
                executorExit(AShellExecutorDeathWithoutStatus);
                fputs("reap while SIGTERM reply is held\n", stderr);
                [recovered reapChildV1:request reply:^(int result, int status) { assert(result == 0 && status == 0); }];
                void (^acknowledge)(int) = fault.heldSignalReply;
                assert(acknowledge);
                fault.heldSignalReply = nil;
                if (lostSignalReply) [workerConnection invalidate];
                else acknowledge(0);
                assert(dispatch_semaphore_wait(done, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC)) == 0);
            }
            int expectedSignal = (deathAfterSignal && !observedAfterSignal) || (pendingSignal && !lostSignalReply) ? SIGTERM : SIGKILL;
            [recovered reapChildV1:request reply:^(int result, int status) {
                code = result;
                if (result == 1) {
                    if (simulateExecutorDeath) assert(WIFSIGNALED(status) && WTERMSIG(status) == expectedSignal);
                    else assert(WIFEXITED(status) && WEXITSTATUS(status) == 3);
                }
            }];
            if (code != 1) fprintf(stderr, "wait after death: %d\n", code);
            assert(code == 1);
            [recovered reapChildV1:request reply:^(int result, int status) { code = result; }];
            assert(code == -ECHILD);
            assert([[NSData dataWithContentsOfFile:marker] isEqualToData:[NSData dataWithBytes:"B" length:1]]);
            const char *line = lateDeathStatus ? "process-broker-late-status-ok\n" :
                simulateExecutorDeath ? "process-broker-executor-death-ok\n" : "process-broker-final-hop-status-ok\n";
            assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
            _Exit(0);
        }
        // Ignore the receipt. Independent observation of the file proves the
        // guest entered, while the extra writer holds the socket open.
        [[first remoteObjectProxyWithErrorHandler:^(NSError *failure) {}] commitChildV1:request reply:^(int result) {}];
        wait_for_marker(marker);
        [first invalidate];

        NSXPCConnection *second = connect_broker(listener);
        id<AShellSpawnBrokerWire> recovered = broker_proxy(second);
        for (unsigned i = 0; i < 100; i++) {
            [recovered childAdmissionV1:request reply:^(int result, int state) { code = result; decision = state; }];
            if (code != EINPROGRESS) break;
            usleep(10000);
        }
        assert(code == 0 && decision == AShellChildCommitted);
        [recovered commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == 0);
        __block int status = -1;
        for (unsigned i = 0; i < 100 && status == -1; i++) {
            [recovered pollChild:request.UUIDString reply:^(int result, int value) {
                assert(result == 0 || result == 1);
                if (result == 1) status = value;
            }];
            if (status == -1) usleep(10000);
        }
        assert(status == 3);
        // Once observed, terminal status must outlive its execution connection.
        [workerConnection invalidate];
        NSXPCConnection *third = connect_broker(listener);
        id<AShellSpawnBrokerWire> racing = broker_proxy(third);
        dispatch_group_t reaps = dispatch_group_create();
        __block int firstReap = -1, secondReap = -1;
        dispatch_group_async(reaps, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [recovered reapChildV1:request reply:^(int result, int value) { firstReap = result; if (result == 1) assert(value == W_EXITCODE(3, 0)); }];
        });
        dispatch_group_async(reaps, dispatch_get_global_queue(QOS_CLASS_DEFAULT, 0), ^{
            [racing reapChildV1:request reply:^(int result, int value) { secondReap = result; if (result == 1) assert(value == W_EXITCODE(3, 0)); }];
        });
        assert(dispatch_group_wait(reaps, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        assert((firstReap == 1 && secondReap == -ECHILD) || (firstReap == -ECHILD && secondReap == 1));
        [racing reapChildV1:request reply:^(int result, int value) { code = result; }];
        assert(code == -ECHILD);
        [racing pollChild:request.UUIDString reply:^(int result, int value) { code = result; }];
        assert(code == -ESRCH);
        [racing commitChildV1:request reply:^(int result) { code = result; }];
        assert(code == 0);
        struct pollfd pending = { .fd = fd, .events = POLLIN };
        assert(poll(&pending, 1, 0) == 0);
        int inherited = atomic_exchange(&writer, -1);
        assert(inherited >= 0 && close(inherited) == 0);
        char byte;
        assert(read(fd, &byte, 1) == 0);
        assert([[NSData dataWithContentsOfFile:marker] isEqualToData:[NSData dataWithBytes:"B" length:1]]);
        close(fd); close(err);
        const char *line = nullDevice ? "process-broker-null-device-ok\n" : "process-broker-admission-ok\n";
        assert(write(STDOUT_FILENO, line, strlen(line)) == (ssize_t)strlen(line));
        // No process is available to kill in the in-process worker fixture.
        _Exit(0);
    }
}
