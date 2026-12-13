#import "PaneWire.h"
#import <ios_system/ios_system.h>
#import "HostPane.h"
#include "NativePane.h"
#include "WorkerLog.h"
#include <errno.h>
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/wait.h>

extern void ashell_extension_connect(const char *, void (^)(NSXPCConnection *, NSError *));
extern void ashell_extension_disconnect(NSXPCConnection *);
extern int ashell_extension_observe(NSXPCConnection *, pid_t, void (^)(int));
extern int ashell_extension_capacity(void);
extern bool ashell_stock_ssh_enabled(void);

static void log_host_library(const char *phase) {
    int saved = errno;
    NSString *path = [NSHomeDirectory() stringByAppendingPathComponent:@"Library"];
    DIR *directory = opendir(path.fileSystemRepresentation);
    int error = directory ? 0 : errno;
    if (directory && closedir(directory)) error = errno;
    os_log_debug(ashell_worker_log(), "Shell host Library capability: phase=%{public}s path=%{public}@ read_error=%d", phase, path, error);
    errno = saved;
}

@interface RemotePane : NSObject
@property(nonatomic, strong) NSXPCConnection *connection;
@property(nonatomic, strong) id<AShellPaneWire> proxy;
@property(nonatomic, strong) NSFileHandle *output;
@property(nonatomic, strong) NSFileHandle *errorOutput;
@property(atomic) BOOL interrupted;
@property(atomic) BOOL cancelled;
@property(atomic) int executorExit; // 0 pending, negative observer outcome, otherwise kernel status + 1
// Both signal fields are protected by @synchronized(pane).
@property(nonatomic) NSUInteger pendingTerminations;
@property(nonatomic) BOOL terminationAcknowledged;
@property(nonatomic, strong) NSUUID *request;
@property(nonatomic, strong) NSFileHandle *completionReader;
@property(nonatomic, strong) NSFileHandle *completionWriter;
@property(nonatomic, strong) NSData *completion;
@property(nonatomic, strong) NSMutableArray<NSURL *> *directories;
@property(nonatomic, copy) NSString *probeDirectory;
@end
@implementation RemotePane
- (void)dealloc {
    [_output closeAndReturnError:NULL];
    [_errorOutput closeAndReturnError:NULL];
    // Only remove our empty disposable directory, never a project tree.
    if (_probeDirectory) rmdir(_probeDirectory.fileSystemRepresentation);
    log_host_library("before_scope_release");
    for (NSURL *url in _directories) {
        [url stopAccessingSecurityScopedResource];
        os_log_debug(ashell_worker_log(), "Shell host directory scope: phase=release url=%{public}@", url.path);
    }
    log_host_library("after_scope_release");
}
@end

// A connection owns its descendants; invalidation releases the whole subtree.
@interface BrokerChild : NSObject
@property(nonatomic) void *job;
@property(nonatomic) BOOL host;
@property(nonatomic) BOOL tracked, dispatchRequested, reaped, exited;
@property(nonatomic) int admissionError, decision, status, waitStatus;
@property(nonatomic, strong) NSData *usage;
@end
@implementation BrokerChild
- (void)dealloc { if (_job) { if (_host) ashell_host_pane_release(_job); else ashell_pane_release(_job); } }
@end

@interface SpawnBroker : NSObject <AShellSpawnBrokerWire>
@property(nonatomic, strong) NSMutableDictionary<NSString *, BrokerChild *> *children;
@property(nonatomic, weak) NSXPCConnection *leaseConnection;
@property(nonatomic, strong) NSUUID *leaseRequest;
@property(nonatomic, copy) int (^claimLease)(void);
@end

static int remote_pane_start(const char *, const char *, unsigned, unsigned, const char *const *,
                             ashell_pane_options *, int *, void **, NSUUID *, int (^)(void));
static int remote_pane_poll_usage(void *, int *, struct rusage *, int *, int *);

@implementation SpawnBroker
- (void)claimPaneCommitV1:(NSUUID *)request reply:(void (^)(int))reply {
    NSXPCConnection *incoming = NSXPCConnection.currentConnection;
    int (^claim)(void) = self.claimLease;
    if (!incoming || incoming != self.leaseConnection || ![self.leaseRequest isEqual:request] || !claim) {
        reply(ESRCH);
        return;
    }
    reply(claim());
}
- (void)bookmarkedDirectory:(NSString *)path reply:(void (^)(NSString *))reply { reply(@(ios_getBookmarkedVersion(path.UTF8String))); }
- (instancetype)init {
    if ((self = [super init])) _children = [NSMutableDictionary new];
    return self;
}
- (void)spawnChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate secretInput:(NSFileHandle *)secretInput reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    [self spawn:command cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate secretInput:secretInput host:NO reply:reply];
}
- (void)spawnHostChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    [self spawn:command cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate secretInput:nil host:YES reply:reply];
}
- (void)spawn:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate secretInput:(NSFileHandle *)secretInput host:(BOOL)host reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply {
    const char **values = calloc(env.count + 2, sizeof(*values));
    if (!values) { reply(ENOMEM, nil, nil, nil); return; }
    NSUInteger count = 0;
    for (NSString *value in env) {
        if (host && ([value hasPrefix:@"ASHELL_WORKER_PID="] || [value hasPrefix:@"ASHELL_WORKER_ROOT_PID="] || [value hasPrefix:@"TMPDIR="])) continue;
        values[count++] = value.UTF8String;
    }
    NSString *temporary = host ? [@"TMPDIR=" stringByAppendingString:NSTemporaryDirectory()] : nil;
    if (temporary) values[count++] = temporary.UTF8String;
    int fd = -1;
    BrokerChild *child = [BrokerChild new];
    child.host = host;
    int secretFd = secretInput ? secretInput.fileDescriptor : -1;
    ashell_pane_options options = { .size = sizeof(options), .tty = tty, .separate_stderr = separate,
        .secret_input_fd = secretInput ? &secretFd : NULL };
    void *job = NULL;
    int error = (host ? ashell_host_pane_spawn_ex : ashell_pane_spawn_ex)(command.UTF8String, cwd.fileSystemRepresentation, cols, rows, values, &options, &fd, &job);
    free(values);
    if (error) { reply(error, nil, nil, nil); return; }
    child.job = job;
    NSString *token = NSUUID.UUID.UUIDString;
    @synchronized (self) { self.children[token] = child; }
    NSFileHandle *output = [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errors = options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    reply(0, token, output, errors);
}
- (void)prepareChildV1:(NSUUID *)request command:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (!request || !command.length || !cwd.isAbsolutePath || !cols || !rows) { reply(EINVAL, nil, nil); return; }
    NSString *token = request.UUIDString;
    BrokerChild *child = [BrokerChild new];
    child.tracked = YES;
    child.admissionError = EINPROGRESS;
    int reservation = 0;
    @synchronized (self) {
        if (self.children[token]) reservation = EALREADY;
        else if (self.children.count >= ASHELL_BROKER_REQUEST_LIMIT) reservation = EAGAIN;
        else self.children[token] = child;
    }
    if (reservation) { reply(reservation, nil, nil); return; }
    __weak SpawnBroker *owner = self;
    __weak BrokerChild *reserved = child;
    int (^claim)(void) = ^int {
        SpawnBroker *broker = owner;
        BrokerChild *entry = reserved;
        if (!broker || !entry) return ESRCH;
        @synchronized (broker) {
            if (broker.children[token] != entry || !entry.dispatchRequested) return ESRCH;
            entry.decision = AShellChildCommitted;
            entry.admissionError = 0;
            return 0;
        }
    };
    const char **values = calloc(env.count + 1, sizeof(*values));
    int error = ENOMEM, fd = -1;
    void *job = NULL;
    ashell_pane_options options = {.size = sizeof(options), .tty = tty, .separate_stderr = separate};
    if (values) {
        for (NSUInteger i = 0; i < env.count; i++) values[i] = env[i].UTF8String;
        error = remote_pane_start(command.UTF8String, cwd.fileSystemRepresentation, cols, rows, values, &options, &fd, &job, request, claim);
        free(values);
    }
    NSFileHandle *output = error ? nil : [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES];
    NSFileHandle *errors = !error && options.stderr_fd >= 0 ? [[NSFileHandle alloc] initWithFileDescriptor:options.stderr_fd closeOnDealloc:YES] : nil;
    @synchronized (self) {
        child.job = job;
        if (self.children[token] != child) error = ECANCELED;
        child.admissionError = error;
        if (!error) child.decision = AShellChildPrepared;
    }
    reply(error, error ? nil : output, error ? nil : errors);
}
- (void)childAdmissionV1:(NSUUID *)request reply:(void (^)(int, int))reply {
    int error = ESRCH, decision = 0;
    if (request) @synchronized (self) {
        BrokerChild *child = self.children[request.UUIDString];
        if (child.tracked) { error = child.admissionError; decision = child.decision; }
    }
    reply(error, decision);
}
- (void)commitChildV1:(NSUUID *)request reply:(void (^)(int))reply {
    if (!request) { reply(EINVAL); return; }
    BrokerChild *child;
    int error = ESRCH;
    BOOL dispatch = NO;
    @synchronized (self) {
        child = self.children[request.UUIDString];
        if (child.tracked) {
            error = child.admissionError;
            dispatch = !error && child.decision == AShellChildPrepared;
            if (dispatch) {
                child.decision = 0;
                child.admissionError = EINPROGRESS;
                child.dispatchRequested = YES;
            }
        }
    }
    if (dispatch) {
        RemotePane *pane = (__bridge RemotePane *)child.job;
        __block int result = EPIPE;
        [pane.proxy commitTrackedPaneV1:request completion:pane.completionWriter reply:^(int code) { result = code; }];
        pane.completionWriter = nil;
        void *abandoned = NULL;
        @synchronized (self) {
            // A racing claim and revocation see the same ledger lock.
            if (child.decision == AShellChildCommitted) error = 0;
            else {
                child.dispatchRequested = NO;
                error = result ?: EPIPE;
                abandoned = child.job;
                child.job = NULL;
            }
            child.admissionError = error;
        }
        if (abandoned) ashell_pane_release(abandoned);
    }
    reply(error);
}
- (BrokerChild *)child:(NSString *)token {
    @synchronized (self) {
        BrokerChild *child = self.children[token];
        return (!child.tracked || (child.decision == AShellChildCommitted && !child.reaped)) ? child : nil;
    }
}
- (void)waitChild:(BrokerChild *)child token:(NSString *)token consume:(BOOL)consume reply:(void (^)(int, int, NSData *))reply {
    int status = 0, waitStatus = 0, available = 0, result = -ECHILD;
    struct rusage usage;
    NSData *usageData = nil;
    BOOL poll;
    @synchronized (self) { poll = self.children[token] == child && !child.reaped && !child.exited; }
    if (poll) {
        result = remote_pane_poll_usage(child.job, &status, &usage, &available, &waitStatus);
        if (result == 1 && available) usageData = [NSData dataWithBytes:&usage length:sizeof(usage)];
    }
    @synchronized (self) {
        if (self.children[token] != child || child.reaped) result = -ECHILD;
        else {
            if (result == 1 && !child.exited) {
                child.exited = YES;
                child.status = status;
                child.waitStatus = waitStatus;
                child.usage = usageData;
            }
            if (child.exited) {
                result = 1;
                status = consume ? child.waitStatus : child.status;
                usageData = child.usage;
                child.reaped = consume;
            }
        }
    }
    reply(result, result == 1 ? status : 0, result == 1 ? usageData : nil);
}
- (void)reapChildV1:(NSUUID *)request reply:(void (^)(int, int))reply {
    NSString *token = request.UUIDString;
    BrokerChild *child = token ? [self child:token] : nil;
    if (!child.tracked) { reply(-ECHILD, 0); return; }
    [self waitChild:child token:token consume:YES reply:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)signalChildV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply {
    if (signal != 0 && signal != SIGTERM) { reply(ENOTSUP); return; }
    BrokerChild *child = request ? [self child:request.UUIDString] : nil;
    if (!child.tracked) { reply(ESRCH); return; }
    RemotePane *pane = (__bridge RemotePane *)child.job;
    @synchronized (pane) {
        int observed = pane.executorExit;
        if (observed > 0 || observed == AShellExecutorDeathWithoutStatus) { reply(ESRCH); return; }
        if (observed < 0 || pane.interrupted) { reply(EPIPE); return; }
        if (signal == SIGTERM) pane.pendingTerminations++;
    }
    void (^finish)(int) = ^(int result) {
        if (signal == SIGTERM) {
            @synchronized (pane) {
                if (!result) pane.terminationAcknowledged = YES;
                pane.pendingTerminations--;
            }
        }
        reply(result);
    };
    id<AShellPaneWire> proxy = [pane.connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        finish(EPIPE);
    }];
    [proxy signalPaneV1:request signal:signal reply:finish];
}
- (void)pollChild:(NSString *)token reply:(void (^)(int, int))reply {
    [self pollChildUsage:token reply:^(int result, int status, NSData *usage) { reply(result, status); }];
}
- (void)pollChildUsage:(NSString *)token reply:(void (^)(int, int, NSData *))reply {
    BrokerChild *child = [self child:token];
    if (child.tracked) { [self waitChild:child token:token consume:NO reply:reply]; return; }
    int status = 0;
    int available = 0;
    struct rusage usage;
    int result = child ? (child.host ? ashell_host_pane_poll_usage : ashell_pane_poll_usage)(child.job, &status, &usage, &available) : -ESRCH;
    reply(result, status, result == 1 && available ? [NSData dataWithBytes:&usage length:sizeof(usage)] : nil);
}
- (void)closeChildInput:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_close_stdin : ashell_pane_close_stdin)(child.job) : ESRCH);
}
- (void)cancelChild:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_cancel : ashell_pane_cancel)(child.job) : ESRCH);
}
- (void)resizeChild:(NSString *)token cols:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_resize : ashell_pane_resize)(child.job, cols, rows) : ESRCH);
}
- (void)interruptChild:(NSString *)token reply:(void (^)(int))reply {
    BrokerChild *child = [self child:token];
    reply(child ? (child.host ? ashell_host_pane_interrupt : ashell_pane_interrupt)(child.job) : ESRCH);
}
- (void)releaseChild:(NSString *)token { @synchronized (self) { [self.children removeObjectForKey:token]; } }
@end



int ashell_pane_capacity(void) { return ashell_extension_capacity(); }

int ashell_pane_spawn(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, int *fd_out, void **job_out) {
    ashell_pane_options options = {.size = sizeof(options), .tty = 1};
    return ashell_pane_spawn_ex(command, cwd, cols, rows, envp, &options, fd_out, job_out);
}
int ashell_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out) {
    return remote_pane_start(command, cwd, cols, rows, envp, options, fd_out, job_out, nil, nil);
}

static int open_completion_channel(RemotePane *pane) {
    int endpoints[2];
    if (socketpair(AF_UNIX, SOCK_DGRAM, 0, endpoints)) return errno;
    if (fcntl(endpoints[0], F_SETFD, FD_CLOEXEC) || fcntl(endpoints[1], F_SETFD, FD_CLOEXEC)) {
        int error = errno;
        close(endpoints[0]);
        close(endpoints[1]);
        return error;
    }
    pane.completionReader = [[NSFileHandle alloc] initWithFileDescriptor:endpoints[0] closeOnDealloc:YES];
    pane.completionWriter = [[NSFileHandle alloc] initWithFileDescriptor:endpoints[1] closeOnDealloc:YES];
    return 0;
}

static int remote_pane_start(const char *command, const char *cwd, unsigned cols, unsigned rows,
                             const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out,
                             NSUUID *request, int (^claim)(void)) {
    if (fd_out) *fd_out = -1;
    if (job_out) *job_out = NULL;
    if (!options || options->size < offsetof(ashell_pane_options, secret_input_fd)) return EINVAL;
    options->stderr_fd = -1;
    if (!command || !cwd || !fd_out || !job_out || !cols || !rows) return EINVAL;
    if (NSThread.isMainThread) return EDEADLK;
    @autoreleasepool {
        NSString *home = NSHomeDirectory();
        for (size_t i = 0; envp && envp[i]; i++)
            if (!strncmp(envp[i], "HOME=", 5)) home = @(envp[i] + 5);
        RemotePane *pane = [RemotePane new];
        pane.request = request;
        if (request) {
            int error = open_completion_channel(pane);
            if (error) return error;
        }
        pane.directories = [NSMutableArray array];
        NSURL *homeURL = [NSURL fileURLWithPath:home isDirectory:YES];
        NSURL *documentsURL = [homeURL URLByAppendingPathComponent:@"Documents" isDirectory:YES];
        NSURL *cwdURL = [NSURL fileURLWithPath:@(cwd) isDirectory:YES];
        log_host_library("before_scope_acquire");
        NSString *container = NSHomeDirectory().stringByResolvingSymlinksInPath;
        NSString *containerPrefix = [container stringByAppendingString:@"/"];
        for (NSURL *url in @[homeURL, documentsURL, cwdURL]) {
            NSString *path = url.path.stringByResolvingSymlinksInPath;
            // The host's own container needs no dynamic grant. Only external
            // bookmarked folders belong to this pane's scope lifetime.
            BOOL owned = [path isEqualToString:container] || [path hasPrefix:containerPrefix];
            BOOL acquired = !owned && [url startAccessingSecurityScopedResource];
            if (acquired) [pane.directories addObject:url];
            os_log_debug(ashell_worker_log(), "Shell host directory scope: phase=acquire url=%{public}@ own_container=%d acquired=%d", path, owned, acquired);
        }
        log_host_library("after_scope_acquire");
        NSError *bookmarkFailure = nil;
        // Default bookmarks carry Foundation's implicit ephemeral sandbox scope.
        // A pathname alone grants no access to the containing app's private files.
        NSData *cwdBookmark = [cwdURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure];
        NSData *homeBookmark = cwdBookmark ? [homeURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure] : nil;
        NSData *documentsBookmark = homeBookmark ? [documentsURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure] : nil;
        if (!cwdBookmark || !homeBookmark || !documentsBookmark) {
            os_log_error(ashell_worker_log(), "Shell pane directory bookmark failed: %{public}@", bookmarkFailure);
            return [bookmarkFailure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)bookmarkFailure.code : EIO;
        }
        // ios_system expands ~name before the command reaches the worker, so
        // ~cloud/file arrives as a path outside HOME and cwd. Grant the host's
        // bookmarked folders as well; skip any that cannot be bookmarked now.
        NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
        NSDictionary *names = [NSUserDefaults.standardUserDefaults dictionaryForKey:@"bookmarkNames"];
        for (id value in [NSSet setWithArray:names.allValues ?: @[]]) {
            if (![value isKindOfClass:NSString.class]) continue;
            NSURL *url = [NSURL fileURLWithPath:value isDirectory:YES];
            NSString *path = url.path.stringByResolvingSymlinksInPath;
            if ([path isEqualToString:container] || [path hasPrefix:containerPrefix]) continue;
            if ([url startAccessingSecurityScopedResource]) [pane.directories addObject:url];
            NSError *failure = nil;
            NSData *bookmark = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&failure];
            if (bookmark) [bookmarks addObject:bookmark];
            else os_log_info(ashell_worker_log(), "Shell pane bookmarked folder skipped: url=%{public}@ error=%{public}@", path, failure);
        }
        // A real create/read/unlink in this host-owned disposable directory proves
        // the worker capability; bookmark resolution or access(W_OK) alone does not.
        NSString *template = [documentsURL.path stringByAppendingPathComponent:@".ashell-pane-access.XXXXXX"];
        char *probe = strdup(template.fileSystemRepresentation);
        if (!probe) return ENOMEM;
        if (!mkdtemp(probe)) { int code = errno; free(probe); return code; }
        pane.probeDirectory = [[NSFileManager defaultManager] stringWithFileSystemRepresentation:probe length:strlen(probe)];
        free(probe);
        NSTimeInterval started = NSProcessInfo.processInfo.systemUptime;
        dispatch_semaphore_t ready = dispatch_semaphore_create(0);
        __block int error = 0;
        const char *requiredGroup = NULL;
        for (size_t i = 0; envp && envp[i]; i++)
            if (!strncmp(envp[i], "ASHELL_REQUIRED_APP_GROUP=", 26)) requiredGroup = envp[i] + 26;
        ashell_extension_connect(requiredGroup, ^(NSXPCConnection *connection, NSError *failure) {
            pane.connection = connection;
            // ExtensionFoundation and Cocoa error numbers are not POSIX errno.
            // In particular, framework code 1 must not masquerade as EPERM.
            error = failure ? ([failure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)failure.code : EIO) : 0;
            if (failure) os_log_error(ashell_worker_log(), "Shell extension launch failed: %{public}@", failure);
            dispatch_semaphore_signal(ready);
        });
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        if (error) return error;
        __weak RemotePane *weak = pane;
        NSXPCConnection *connection = pane.connection;
        __weak NSXPCConnection *peer = connection;
        void (^controlLost)(void) = ^{
            RemotePane *lost = weak;
            lost.interrupted = YES;
            // Start retirement so the observer resolves even if the peer stays alive.
            if (lost.request) ashell_extension_disconnect(lost.connection);
        };
        connection.interruptionHandler = controlLost;
        connection.invalidationHandler = ^{
            controlLost();
            // Drop descendant leases when this connection is invalidated.
            peer.exportedObject = nil;
        };
        if (request) {
            SpawnBroker *lease = (SpawnBroker *)connection.exportedObject;
            lease.leaseConnection = connection;
            lease.leaseRequest = request;
            lease.claimLease = claim;
        }
        pane.connection.remoteObjectInterface = [NSXPCInterface interfaceWithProtocol:@protocol(AShellPaneWire)];
        [pane.connection resume];
        pane.proxy = [pane.connection synchronousRemoteObjectProxyWithErrorHandler:^(NSError *failure) {}];
        NSMutableArray *env = [NSMutableArray array];
        for (size_t i = 0; envp && envp[i]; i++) [env addObject:@(envp[i])];
        __block int fd = -1, err_fd = -1;
        BOOL separate = options->separate_stderr != 0;
        int secretFd = ashell_pane_secret_input_fd(options);
        NSFileHandle *secretInput = secretFd < 0 ? nil : [[NSFileHandle alloc] initWithFileDescriptor:secretFd closeOnDealloc:NO];
        __block pid_t workerPID = 0;
        error = EPIPE;
        void (^adopt)(int, NSFileHandle *, NSFileHandle *, int) = ^(int code, NSFileHandle *handle, NSFileHandle *errorHandle, int pid) {
            workerPID = pid;
            error = code;
            if (error) return;
            if (!handle || (separate && !errorHandle)) { error = EPROTO; return; }
            fd = fcntl(handle.fileDescriptor, F_DUPFD_CLOEXEC, 0);
            if (fd < 0) { error = errno; return; }
            if (separate) {
                err_fd = fcntl(errorHandle.fileDescriptor, F_DUPFD_CLOEXEC, 0);
                if (err_fd < 0) { error = errno; return; }
            }
            pane.output = handle;
            pane.errorOutput = errorHandle;
        };
        if (request) {
            [pane.proxy preparePaneV1:request command:@(command) cwd:cwdBookmark home:homeBookmark documents:documentsBookmark bookmarks:bookmarks probe:pane.probeDirectory env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:separate stockSSH:ashell_stock_ssh_enabled() reply:adopt];
        } else {
            [pane.proxy spawn:@(command) cwd:cwdBookmark home:homeBookmark documents:documentsBookmark bookmarks:bookmarks probe:pane.probeDirectory env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:separate secretInput:secretInput stockSSH:ashell_stock_ssh_enabled() reply:adopt];
        }
        if (rmdir(pane.probeDirectory.fileSystemRepresentation) == 0) pane.probeDirectory = nil;
        if (!error && request) {
            if (workerPID <= 0 || connection.processIdentifier != workerPID) error = EPROTO;
            else error = ashell_extension_observe(connection, workerPID, ^(int status) {
                weak.executorExit = status < 0 ? status : status + 1;
            });
        } else if (!request && workerPID > 0) {
            // Preserve the legacy best-effort registration after immediate spawn.
            ashell_extension_observe(connection, workerPID, nil);
        }
        int nameLength;
        const char *name = ashell_worker_command_name(command, &nameLength);
        os_log_info(ashell_worker_log(), "Shell extension spawn: command=%{public}.*s real_pid=%d error=%d startup_ms=%.3f",
            nameLength, name, workerPID, error, (NSProcessInfo.processInfo.systemUptime - started) * 1000);
        if (error) {
            if (fd >= 0) close(fd);
            if (err_fd >= 0) close(err_fd);
            int spawnError = error;
            [pane.proxy terminate:^{}];
            ashell_extension_disconnect(pane.connection);
            return spawnError;
        }
        *fd_out = fd;
        options->stderr_fd = err_fd;
        *job_out = (__bridge_retained void *)pane;
        return 0;
    }
}
int ashell_pane_poll(void *job, int *status_out) {
    return ashell_pane_poll_usage(job, status_out, NULL, NULL);
}
int ashell_pane_poll_usage(void *job, int *status_out, struct rusage *usage_out, int *usage_available) {
    return remote_pane_poll_usage(job, status_out, usage_out, usage_available, NULL);
}

static int read_completion(RemotePane *pane, int *status, struct rusage *usage, int *available) {
    ashell_pane_completion record;
    @synchronized (pane) {
        if (!pane.completion) {
            unsigned char bytes[sizeof(record) + 1];
            ssize_t count = recv(pane.completionReader.fileDescriptor, bytes, sizeof(bytes), MSG_DONTWAIT);
            // The sender can vanish before writing. Darwin then reports a
            // reset, which is not a terminal record and must not mask the observer.
            if (count < 0) {
                switch (errno) {
                    case EAGAIN: case EINTR: case ECONNRESET: case ENOTCONN: return 0;
                    default: return -errno;
                }
            }
            if (count != sizeof(record)) return -EPROTO;
            pane.completion = [NSData dataWithBytes:bytes length:sizeof(record)];
        }
        memcpy(&record, pane.completion.bytes, sizeof(record));
    }
    if (record.result == 1) {
        *status = record.status;
        if (record.usage_available && usage) *usage = record.usage;
        if (available) *available = record.usage_available;
    }
    return record.result == 1 || record.result < 0 ? record.result : -EPROTO;
}

static int remote_pane_poll_usage(void *job, int *status_out, struct rusage *usage_out, int *usage_available, int *wait_status) {
    if (usage_available) *usage_available = 0;
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || !status_out) return -EINVAL;
    if (pane.request) {
        // Sample death first: a report sent before death is already readable.
        int observed = pane.executorExit;
        int reported = read_completion(pane, status_out, usage_out, usage_available);
        if (reported) {
            if (reported == 1 && wait_status) *wait_status = W_EXITCODE(*status_out & 0xff, 0);
            return reported;
        }
        if (observed < 0 && observed != AShellExecutorDeathWithoutStatus) return -EPIPE;
        if (observed) {
            int raw = observed - 1;
            if (observed == AShellExecutorDeathWithoutStatus) {
                // A confirmed death is terminal even without a kernel status.
                // The acknowledgment supplies a fallback, not the cause of death.
                @synchronized (pane) {
                    if (!pane.terminationAcknowledged && pane.pendingTerminations) return 0;
                    raw = W_EXITCODE(0, pane.terminationAcknowledged ? SIGTERM : SIGKILL);
                }
            }
            if (WIFSIGNALED(raw)) *status_out = 128 + WTERMSIG(raw);
            else if (WIFEXITED(raw)) *status_out = WEXITSTATUS(raw);
            else return -EIO;
            if (wait_status) *wait_status = raw;
            return 1;
        }
        // Connection loss may arrive before the armed exit observer runs.
        if (pane.interrupted) return 0;
    } else {
        if (pane.cancelled) { *status_out = 137; return 1; }
        if (pane.interrupted) return -EPIPE;
    }
    // The worker closes its socket streams before publishing completion. A
    // hangup is observable even with unread output; keep polling local until
    // then instead of waking the worker with an XPC request on every poll.
    struct pollfd output = {.fd = pane.output.fileDescriptor, .events = POLLIN};
    int ready = poll(&output, 1, 0);
    if (ready < 0) return errno == EINTR ? 0 : -errno;
    if (output.revents & POLLNVAL) return -EBADF;
    if (!(output.revents & (POLLHUP | POLLERR))) return 0;
    __block int result = -EPIPE;
    [pane.proxy pollUsage:^(int value, int status, NSData *usage) {
        result = value;
        if (value == 1) {
            *status_out = status;
            if (wait_status) *wait_status = W_EXITCODE(status & 0xff, 0);
        }
        if (value == 1 && usage.length == sizeof(struct rusage)) {
            if (usage_out) memcpy(usage_out, usage.bytes, sizeof(struct rusage));
            if (usage_available) *usage_available = 1;
        }
    }];
    if (result == -EPIPE) {
        pane.interrupted = YES;
        if (pane.request) {
            ashell_extension_disconnect(pane.connection);
            return 0;
        }
    }
    return result;
}
int ashell_pane_resize(void *job, unsigned cols, unsigned rows) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy resize:cols rows:rows reply:^(int error) { result = error; }];
    return result;
}
int ashell_pane_close_stdin(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy closeInput:^(int error) { result = error; }];
    return result;
}
__attribute__((used, visibility("default"))) void ashell_pane_sftp_escape_control(void *job, bool interrupt, void (^reply)(bool)) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) { reply(false); return; }
    id<AShellPaneWire> proxy = [pane.connection remoteObjectProxyWithErrorHandler:^(NSError *error) {
        reply(false);
    }];
    [proxy controlSFTPEscape:interrupt reply:^(BOOL handled) { reply(handled); }];
}
int ashell_pane_interrupt(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane || pane.interrupted) return ESRCH;
    __block int result = EPIPE;
    [pane.proxy interrupt:^(int error) { result = error; }];
    return result;
}
int ashell_pane_cancel(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane) return EINVAL;
    pane.cancelled = YES;
    pane.interrupted = YES;
    [pane.proxy terminate:^{}];
    ashell_extension_disconnect(pane.connection);
    return 0;
}
void ashell_pane_release(void *job) {
    if (!job) return;
    RemotePane *pane = (__bridge_transfer RemotePane *)job;
    [pane.proxy releasePane];
    [pane.proxy terminate:^{}];
    ashell_extension_disconnect(pane.connection);
}

NSObject<AShellSpawnBrokerWire> *ashell_spawn_broker(void) { return [SpawnBroker new]; }
