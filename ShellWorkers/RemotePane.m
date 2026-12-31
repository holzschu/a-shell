#import "PaneWire.h"
#import <ios_system/ios_system.h>
#import "HostPane.h"
#include "IndexedPreopens.h"
#include "NativePane.h"
#include "ScriptInterpreter.h"
#include "WorkerLog.h"
#include <errno.h>
#include <dlfcn.h>
#include <dirent.h>
#include <fcntl.h>
#include <poll.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <limits.h>
#include <unistd.h>
#include <sys/socket.h>
#include <sys/stat.h>
#include <termios.h>
#include <sys/wait.h>

// The Simulator loads both the host and the worker into one process. Give
// their private receipt classes different Objective-C runtime names.
#define BrokerRemoteChild HostIndexedChild
#include "IndexedForkSender.h"
#undef BrokerRemoteChild

// A pipeline sibling can have changed ios_currentPid() since this command started.
static pid_t hostCommandPid(void) {
    bool (*workerRoot)(void) = dlsym(RTLD_DEFAULT, "ios_is_registered_worker_root");
    if (workerRoot && workerRoot()) return -1;
    pid_t (*current)(void) = dlsym(RTLD_DEFAULT, "ios_commandPid");
    return current && ios_getContext() ? current() : -1;
}

static NSObject<AShellSpawnBrokerWire> *sceneBroker(void);

__attribute__((used, visibility("default"))) int ashell_host_process_control(int operation, int target, int value) {
    if (operation != AShellProcessUmask && operation != AShellProcessSpawnSignalState &&
        (operation < AShellProcessGetPID || operation > AShellProcessSetSID)) return -ENOTSUP;
    id<AShellSpawnBrokerWire> broker = sceneBroker();
    if (!broker) return -ENOTSUP;
    __block int result = -EPIPE;
    [broker processControlV1:operation target:target value:value reply:^(int status) { result = status; }];
    return result;
}

static int openNullDevice(int access, int *opened) {
    if (access != O_RDONLY && access != O_WRONLY && access != O_RDWR) return EINVAL;
    *opened = open("/dev/null", access | O_CLOEXEC | O_NOFOLLOW);
    return *opened < 0 ? errno : 0;
}

// A scene can prepare spawn redirections before the child has a worker lease.
// Keep this separate from the worker callback, which must go through its broker.
__attribute__((used, visibility("default"))) int ashell_scene_open_null_device(int access, int *opened) {
    if (!opened) return EINVAL;
    *opened = -1;
    if (hostCommandPid() < 0) return ENOTSUP;
    return openNullDevice(access, opened);
}

// Match ordinary WasmKit commands for absolute paths such as $HOME and $TMPDIR.
// Keep relative paths pinned to the launch directory. Workers use their own grants.
__attribute__((used, visibility("default"))) int ashell_scene_open_indexed_preopens(int *cwd, int *root) {
    if (!cwd || !root || cwd == root) return EINVAL;
    if (hostCommandPid() < 0) return ENOTSUP;
    int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) return errno;
    int absolute = open("/", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (absolute < 0) {
        int error = errno;
        close(directory);
        return error;
    }
    *cwd = directory;
    *root = absolute;
    return 0;
}

__attribute__((used, visibility("default"))) int ashell_worker_submit_indexed_fork(
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, int continuation, void **job, int *pid) {
    return submit_indexed_child(sceneBroker() ?: ashell_spawn_broker(), NO, nil, argv, cwd, envp, slots, count, directory, image, continuation, NULL, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_worker_submit_indexed_spawn(
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, void **job, int *pid) {
    return submit_indexed_child(sceneBroker() ?: ashell_spawn_broker(), YES, nil, argv, cwd, envp, slots, count, directory, image, -1, NULL, job, pid);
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
    return submit_indexed_child(sceneBroker() ?: ashell_spawn_broker(), YES, nil, argv, cwd, envp, slots, count, directory, image, -1, setup, job, pid);
}

__attribute__((used, visibility("default"))) int ashell_wasi_spawn_stock(
        const char *path, int cwd, const char *const *argv, const char *const *envp,
        const int streams[3], void **job, int *pid) {
    return submit_native_stock(sceneBroker() ?: ashell_spawn_broker(), path, cwd, -1, argv, envp, streams, job, pid);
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
// Serialize guest RPCs and event state without blocking termination bookkeeping.
@property(nonatomic, strong, readonly) NSObject *guestJobLock;
@property(nonatomic) int stopRequested, stoppedPending;
@property(nonatomic) BOOL guestStopped, continuedPending;
@property(nonatomic, strong) NSUUID *request;
// Set only when the host owns the pane's logical terminal; close hangs it up.
@property(atomic, strong) NSUUID *terminalRequest;
@property(nonatomic, strong) NSFileHandle *completionReader;
@property(nonatomic, strong) NSFileHandle *completionWriter;
@property(nonatomic, strong) NSData *completion;
@property(nonatomic, strong) NSMutableArray<NSURL *> *directories;
@property(nonatomic, copy) NSString *probeDirectory;
@end
@implementation RemotePane
- (instancetype)init {
    if ((self = [super init])) _guestJobLock = [NSObject new];
    return self;
}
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

// Called under the guest job lock. Do not turn the STOP request into an event
// until the worker reports that the indexed guest has actually parked.
static int guest_job_control(RemotePane *pane, int signal) {
    if (pane.executorExit || pane.cancelled) return ESRCH;
    if (pane.interrupted) return EPIPE;
    __block int result = EPIPE;
    __block BOOL parked = NO;
    [pane.proxy guestJobControlV1:pane.request signal:signal reply:^(int status, BOOL stopped) {
        result = status;
        parked = stopped;
    }];
    if (result) return result;
    if (signal == SIGCONT) {
        // The worker samples the parked state under the same lock as resume.
        pane.continuedPending |= pane.stopRequested && parked;
        // An unconsumed STOP is obsolete once this guest is running again.
        pane.stoppedPending = pane.stopRequested = 0;
        pane.guestStopped = NO;
        return 0;
    }
    if ((signal == SIGSTOP || signal == SIGTSTP) && !pane.stopRequested) pane.stopRequested = signal;
    if (pane.stopRequested && parked && !pane.guestStopped) {
        // A new stop supersedes a continuation the parent hasn't observed.
        pane.continuedPending = NO;
        pane.guestStopped = YES;
        pane.stoppedPending = W_STOPCODE(pane.stopRequested);
    }
    return 0;
}

// Logical IDs never alias a recycled worker PID or an unrelated scope.
static int reserve_process_id(void) {
    static atomic_int next = 1;
    int pid = atomic_load_explicit(&next, memory_order_relaxed);
    while (pid < INT_MAX) {
        if (atomic_compare_exchange_weak_explicit(&next, &pid, pid + 1, memory_order_relaxed, memory_order_relaxed)) return pid;
    }
    return 0;
}

@interface LogicalProcess : NSObject
@property(nonatomic) int pid, parentPID, group, session, creationMask;
@property(nonatomic) uint64_t spawnSignalMask, spawnSignalIgnored;
@property(nonatomic) BOOL admitted;
@end
@implementation LogicalProcess
@end

@interface ProcessDomain : NSObject
@property(nonatomic, strong, readonly) NSMapTable<NSNumber *, LogicalProcess *> *processes;
@property(nonatomic) int terminalSession, foregroundGroup;
@property(nonatomic) uint64_t sceneTicket;
@property(nonatomic, strong) NSNumber *terminalDevice;
@property(nonatomic, strong) NSSet<NSData *> *terminalStreams;
@property(nonatomic) struct termios terminalAttributes;
- (BOOL)hasGroup:(int)group inSession:(int)session;
@end
@implementation ProcessDomain
- (instancetype)init {
    if ((self = [super init])) _processes = [NSMapTable strongToWeakObjectsMapTable];
    return self;
}
- (BOOL)hasGroup:(int)group inSession:(int)session {
    for (LogicalProcess *member in self.processes.objectEnumerator)
        if (member.admitted && member.group == group && member.session == session) return YES;
    return NO;
}
@end

// A connection owns its descendants; invalidation releases the whole subtree.
@interface BrokerChild : NSObject
@property(nonatomic) void *job;
@property(nonatomic) BOOL host;
@property(nonatomic) BOOL tracked, dispatchRequested, reaped, exited;
@property(nonatomic) int admissionError, decision, status, waitStatus;
@property(nonatomic, strong) NSData *usage;
@property(nonatomic, strong) LogicalProcess *process;
@end
@implementation BrokerChild
- (void)dealloc { if (_job) { if (_host) ashell_host_pane_release(_job); else ashell_pane_release(_job); } }
@end

@interface SpawnBroker : NSObject <AShellSpawnBrokerWire>
@property(nonatomic) pid_t commandPID;
@property(nonatomic, strong) NSMutableDictionary<NSString *, BrokerChild *> *children;
@property(nonatomic, weak) NSXPCConnection *leaseConnection;
@property(nonatomic, weak) NSXPCConnection *compilerConnection;
@property(nonatomic, copy) NSString *leaseHome;
@property(nonatomic, strong) NSUUID *leaseRequest;
@property(nonatomic, copy) int (^claimLease)(void);
@property(nonatomic, strong) ProcessDomain *processDomain;
@property(nonatomic, strong) LogicalProcess *process;
@property(nonatomic, strong) AShellHostCompilerLease *compilerLease;
@property(nonatomic) BOOL compilerDisconnected;
- (void)cancelHostCompilerRequests;
@end

typedef void (^PaneAdopt)(int, NSFileHandle *, NSFileHandle *, int);
typedef void (^IndexedPrepare)(id<AShellPaneWire>, NSData *, NSData *, NSData *, NSArray<NSData *> *, NSString *, NSArray<NSString *> *, PaneAdopt);

static int remote_pane_start(const char *, const char *, unsigned, unsigned, const char *const *,
                             ashell_pane_options *, int *, void **, NSUUID *, int (^)(void), ProcessDomain *, LogicalProcess *, IndexedPrepare);
static int remote_pane_poll_usage(void *, int *, struct rusage *, int *, int *);

static NSData *terminal_identity(int fd) {
    struct stat info;
    if (fd < 0 || fstat(fd, &info) || !(S_ISFIFO(info.st_mode) || S_ISSOCK(info.st_mode))) return nil;
    uint64_t identity[] = {(uint64_t)info.st_dev, (uint64_t)info.st_ino};
    return [NSData dataWithBytes:identity length:sizeof(identity)];
}

// The standalone broker fixture and builds without the scene have no input lease.
extern uint64_t ashell_scene_wasm_ticket(void) __attribute__((weak_import));
extern int ashell_scene_child_tty(uint64_t, int, int, int, struct termios *) __attribute__((weak_import));

extern void ashell_preview_file(uint64_t, int, void (^)(int)) __attribute__((weak_import));

@implementation SpawnBroker
- (void)dealloc { [_compilerLease cancel]; }
- (void)cancelHostCompilerRequests {
    AShellHostCompilerLease *lease;
    @synchronized (self) {
        self.compilerDisconnected = YES;
        lease = self.compilerLease;
    }
    [lease cancel];
}

- (void)previewFileV1:(NSFileHandle *)file reply:(void (^)(int))reply {
    ProcessDomain *domain = self.processDomain;
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    uint64_t ticket = 0;
    if (connection && connection == self.leaseConnection && domain && file) @synchronized (domain) {
        LogicalProcess *caller = self.process;
        if (caller.admitted && caller.session == domain.terminalSession && caller.group == domain.foregroundGroup)
            ticket = domain.sceneTicket;
    }
    if (!ticket || !ashell_preview_file) { reply(ENOTTY); return; }
    int fd = file.fileDescriptor;
    struct stat info;
    if (fstat(fd, &info)) { reply(errno); return; }
    if (!S_ISREG(info.st_mode) || (fcntl(fd, F_GETFL) & O_ACCMODE) != O_RDONLY) { reply(EACCES); return; }
    ashell_preview_file(ticket, fd, reply);
}
- (int)registerTerminal:(int)host input:(int)input output:(int)output {
    NSData *channel = terminal_identity(host), *reader = terminal_identity(input), *writer = terminal_identity(output);
    if (!channel || !reader || !writer) return ENOTTY;
    [self ensureProcessDomain];
    ProcessDomain *domain = self.processDomain;
    if (!domain) return EAGAIN;
    @synchronized (domain) {
        if (domain.terminalDevice || domain.terminalStreams) return EBUSY;
        struct termios attrs = {
            .c_iflag = ICRNL | IXON, .c_oflag = OPOST | ONLCR, .c_cflag = CS8 | CREAD,
            .c_lflag = ICANON | ECHO | ISIG | IEXTEN, .c_ispeed = B38400, .c_ospeed = B38400,
        };
        memset(attrs.c_cc, _POSIX_VDISABLE, sizeof(attrs.c_cc));
        attrs.c_cc[VINTR] = 3; attrs.c_cc[VQUIT] = 28; attrs.c_cc[VERASE] = 127;
        attrs.c_cc[VKILL] = 21; attrs.c_cc[VEOF] = 4; attrs.c_cc[VSUSP] = 26;
        attrs.c_cc[VSTART] = 17; attrs.c_cc[VSTOP] = 19; attrs.c_cc[VMIN] = 1; attrs.c_cc[VTIME] = 0;
        domain.terminalAttributes = attrs;
        domain.terminalStreams = [NSSet setWithArray:@[channel, reader, writer]];
    }
    return 0;
}
- (void)streamTerminalV1:(NSFileHandle *)descriptor operation:(int)operation value:(int)value attributes:(NSData *)attributes reply:(void (^)(int, NSData *))reply {
    NSXPCConnection *connection = NSXPCConnection.currentConnection;
    ProcessDomain *domain = self.processDomain;
    NSData *identity = descriptor ? terminal_identity(descriptor.fileDescriptor) : nil;
    NSData *output = [NSData data];
    int status = -ENOTTY;
    if (connection && connection == self.leaseConnection && domain && identity) @synchronized (domain) {
        LogicalProcess *caller = self.process;
        if (caller.admitted && caller.session == domain.terminalSession && domain.sceneTicket && ashell_scene_child_tty) {
            struct termios attrs = {0};
            if (operation == AShellTTYSetAttributes && attributes.length != sizeof(attrs)) {
                status = -EINVAL;
            } else if (operation == AShellTTYSetAttributes && caller.group != domain.foregroundGroup) {
                status = -EPERM;
            } else {
                if (operation == AShellTTYSetAttributes) [attributes getBytes:&attrs length:sizeof(attrs)];
                status = ashell_scene_child_tty(domain.sceneTicket, descriptor.fileDescriptor, operation, value, &attrs);
                if (!status && operation == AShellTTYGetAttributes)
                    output = [NSData dataWithBytes:&attrs length:sizeof(attrs)];
                if (!status && (operation == AShellTTYGetGroup || operation == AShellTTYSetGroup))
                    status = [self foregroundGroup:operation device:UINT64_MAX group:value];
            }
        } else if (caller.admitted && caller.session == domain.terminalSession && [domain.terminalStreams containsObject:identity]) {
            switch (operation) {
                case AShellTTYGetAttributes: {
                    struct termios attrs = domain.terminalAttributes;
                    output = [NSData dataWithBytes:&attrs length:sizeof(attrs)];
                    status = 0;
                    break;
                }
                case AShellTTYSetAttributes: {
                    struct termios attrs;
                    if (attributes.length != sizeof(attrs) || (value != TCSANOW && value != TCSADRAIN && value != TCSAFLUSH)) {
                        status = -EINVAL;
                        break;
                    }
                    [attributes getBytes:&attrs length:sizeof(attrs)];
                    // Promoted command input also uses ICANON and VEOF. Keep
                    // rejecting changes to keys the relay does not interpret.
                    struct termios current = domain.terminalAttributes;
                    current.c_cc[VEOF] = attrs.c_cc[VEOF];
                    if (value != TCSANOW || ((current.c_lflag ^ attrs.c_lflag) & ~(ECHO | ICANON)) ||
                        current.c_iflag != attrs.c_iflag || current.c_oflag != attrs.c_oflag ||
                        current.c_cflag != attrs.c_cflag || current.c_ispeed != attrs.c_ispeed ||
                        current.c_ospeed != attrs.c_ospeed || memcmp(current.c_cc, attrs.c_cc, sizeof(current.c_cc))) {
                        status = -ENOTSUP;
                        break;
                    }
                    current.c_lflag = attrs.c_lflag;
                    domain.terminalAttributes = current;
                    status = 0;
                    break;
                }
                case AShellTTYGetGroup: status = value == 0 ? domain.foregroundGroup : -EINVAL; break;
                case AShellTTYSetGroup:
                    if (value <= 0) status = -EINVAL;
                    else if (![domain hasGroup:value inSession:caller.session]) status = -EPERM;
                    else { domain.foregroundGroup = value; status = 0; }
                    break;
                default: status = -EINVAL; break;
            }
        }
    }
    reply(status, output);
}
- (void)ensureProcessDomain {
    @synchronized (self) {
        if (self.processDomain) return;
        int pid = self.commandPID ?: reserve_process_id();
        if (!pid) return;
        ProcessDomain *domain = [ProcessDomain new];
        LogicalProcess *root = [LogicalProcess new];
        root.pid = root.group = root.session = pid;
        root.creationMask = 0022;
        root.admitted = YES;
        domain.terminalSession = domain.foregroundGroup = pid;
        if (self.commandPID && ashell_scene_wasm_ticket) domain.sceneTicket = ashell_scene_wasm_ticket();
        [domain.processes setObject:root forKey:@(pid)];
        self.process = root;
        self.processDomain = domain;
    }
}
- (int)waitJobEvent:(int)pid flags:(int)flags {
    if (pid <= 0 || !(flags & (AShellJobStopped | AShellJobContinued)) ||
        (flags & ~(AShellJobPeek | AShellJobStopped | AShellJobContinued))) return -EINVAL;
    RemotePane *pane = nil;
    @synchronized (self) {
        for (BrokerChild *child in self.children.objectEnumerator) {
            if (child.tracked && child.decision == AShellChildCommitted && !child.reaped &&
                child.process.pid == pid && child.process.parentPID == self.process.pid) {
                pane = (__bridge RemotePane *)child.job;
                break;
            }
        }
    }
    if (!pane) return -ECHILD;
    @synchronized (pane.guestJobLock) {
        int error = pane.stopRequested && !pane.guestStopped
            ? guest_job_control(pane, 0) : 0;
        if ((flags & AShellJobStopped) && pane.stoppedPending) {
            int status = pane.stoppedPending;
            if (!(flags & AShellJobPeek)) pane.stoppedPending = 0;
            return status;
        }
        if ((flags & AShellJobContinued) && pane.continuedPending) {
            if (!(flags & AShellJobPeek)) pane.continuedPending = NO;
            return W_STOPCODE(SIGCONT);
        }
        if (error && error != ESRCH) return -error;
    }
    return 0;
}
- (int)processControl:(int)operation target:(int)target value:(int)value {
    if (operation == AShellProcessWaitJobEvent) return [self waitJobEvent:target flags:value];
    [self ensureProcessDomain];
    ProcessDomain *domain = self.processDomain;
    LogicalProcess *caller = self.process;
    if (!caller) return -EAGAIN;
    @synchronized (domain) {
        if (!caller.admitted) return -ESRCH;
        if (operation == AShellProcessGetPID) return caller.pid;
        if (operation == AShellProcessGetParentPID) return caller.parentPID;
        if (operation == AShellProcessUmask) {
            if (target == 1 && value == 0) return caller.creationMask;
            if (target != 0) return -EINVAL;
            int previous = caller.creationMask;
            caller.creationMask = value & 0777;
            return previous;
        }
        if (operation == AShellProcessSpawnSignalState) {
            if (value || target < 0 || target >= 8) return -EINVAL;
            // The guest imports four low-first 16-bit words per signal set.
            uint64_t bits = target < 4 ? caller.spawnSignalMask : caller.spawnSignalIgnored;
            return (int)((bits >> (16 * (target % 4))) & UINT16_MAX);
        }
        if (operation == AShellProcessSetSID) {
            if ([domain hasGroup:caller.pid inSession:caller.session]) return -EPERM;
            caller.session = caller.group = caller.pid;
            return caller.session;
        }
        if (target < 0) return -EINVAL;
        LogicalProcess *subject = target ? [domain.processes objectForKey:@(target)] : caller;
        if (!subject.admitted) return -ESRCH;
        switch (operation) {
            case AShellProcessGetPGID: return subject.group;
            case AShellProcessGetSID: return subject.session;
            case AShellProcessSetPGID: {
                if (value < 0) return -EINVAL;
                if (subject != caller && subject.parentPID != caller.pid) return -ESRCH;
                if (subject.session != caller.session || subject.session == subject.pid) return -EPERM;
                int group = value ?: subject.pid;
                if (group != subject.pid && ![domain hasGroup:group inSession:subject.session]) return -EPERM;
                subject.group = group;
                return 0;
            }
            default: return -EINVAL;
        }
    }
}
- (int)foregroundGroup:(int)operation device:(uint64_t)device group:(int)group {
    [self ensureProcessDomain];
    ProcessDomain *domain = self.processDomain;
    LogicalProcess *caller = self.process;
    if (!caller) return -EAGAIN;
    @synchronized (domain) {
        if (!caller.admitted || caller.session != domain.terminalSession || domain.terminalStreams) return -ENOTTY;
        NSNumber *identity = @(device);
        if (domain.terminalDevice && ![domain.terminalDevice isEqual:identity]) return -ENOTTY;
        if (operation == AShellTTYGetForegroundGroup) {
            if (group) return -EINVAL;
            domain.terminalDevice = identity;
            return domain.foregroundGroup;
        }
        if (operation != AShellTTYSetForegroundGroup || group <= 0) return -EINVAL;
        if (![domain hasGroup:group inSession:caller.session]) return -EPERM;
        domain.terminalDevice = identity;
        domain.foregroundGroup = group;
        return 0;
    }
}
- (void)processControlV1:(int)operation target:(int)target value:(int)value reply:(void (^)(int))reply {
    if (self.leaseRequest && self.leaseConnection != NSXPCConnection.currentConnection) { reply(-ESRCH); return; }
    reply([self processControl:operation target:target value:value]);
}
- (void)foregroundGroupV1:(int)operation device:(uint64_t)device group:(int)group reply:(void (^)(int))reply {
    if (self.leaseRequest && self.leaseConnection != NSXPCConnection.currentConnection) { reply(-ESRCH); return; }
    reply([self foregroundGroup:operation device:device group:group]);
}
- (void)reservedChildProcessIDV1:(NSUUID *)request reply:(void (^)(int))reply {
    if (!request || (self.leaseRequest && self.leaseConnection != NSXPCConnection.currentConnection)) {
        reply(-ESRCH);
        return;
    }
    int pid = -ESRCH;
    @synchronized (self) {
        BrokerChild *child = self.children[request.UUIDString];
        if (child.decision == AShellChildPrepared && !child.admissionError) pid = child.process.pid;
    }
    reply(pid);
}
- (void)childProcessIDV1:(NSUUID *)request reply:(void (^)(int))reply {
    if (self.leaseRequest && self.leaseConnection != NSXPCConnection.currentConnection) { reply(-ESRCH); return; }
    int pid = -ESRCH;
    if (request) @synchronized (self) {
        BrokerChild *child = self.children[request.UUIDString];
        if (child.decision == AShellChildCommitted && !child.reaped) pid = child.process.pid;
    }
    reply(pid);
}
- (void)openNullDeviceV1:(int)access reply:(void (^)(int, NSFileHandle *))reply {
    NSXPCConnection *incoming = NSXPCConnection.currentConnection;
    if (!incoming || incoming != self.leaseConnection || !self.leaseRequest) { reply(ESRCH, nil); return; }
    int fd = -1;
    int error = openNullDevice(access, &fd);
    if (error) { reply(error, nil); return; }
    reply(0, [[NSFileHandle alloc] initWithFileDescriptor:fd closeOnDealloc:YES]);
}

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
// The registered worker remains the child observed by waitpid. Only its
// compiler invocation runs in Full, with the streams already selected by Make.
- (void)runHostCompilerV1:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles env:(NSArray<NSString *> *)env reply:(void (^)(int, int))reply {
    NSXPCConnection *incoming = NSXPCConnection.currentConnection;
    if (!incoming || incoming != self.compilerConnection) { reply(ESRCH, 0); return; }
    AShellHostCompilerLease *lease;
    int error = 0;
    @synchronized (self) {
        if (self.compilerDisconnected) error = ECANCELED;
        else if (self.compilerLease) error = EBUSY;
        else self.compilerLease = lease = [AShellHostCompilerLease new];
    }
    if (error) { reply(error, 0); return; }
    // Let XPC deliver disconnect and control events while the compiler settles.
    // Capture the request's file handles and arguments for the asynchronous run.
    __weak SpawnBroker *owner = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        [SpawnBroker runHostCompiler:command arguments:arguments descriptors:descriptors handles:handles env:env lease:lease reply:^(int result, int status) {
            SpawnBroker *broker = owner;
            if (broker) @synchronized (broker) {
                if (broker.compilerLease == lease) broker.compilerLease = nil;
            }
            reply(result, status);
        }];
    });
}
+ (void)runHostCompiler:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles env:(NSArray<NSString *> *)env lease:(AShellHostCompilerLease *)lease reply:(void (^)(int, int))reply {
    if (![command isEqualToString:@"clang"] && ![command isEqualToString:@"cc"]) {
        reply(ENOENT, 0);
        return;
    }
    if (!arguments.count || env.count > 1) { reply(EINVAL, 0); return; }
    // Missing in the recipe means ordinary, even if the host uses fork or spawn.
    if (!env.count) env = @[@"ASHELL_POSIX_PROFILE="];
    const char *argv[257], *envp[257];
    int error = decode_process_vector(arguments, NO, argv);
    if (!error) error = decode_process_vector(env, YES, envp);
    if (error) { reply(error, 0); return; }
    if (![env.firstObject hasPrefix:@"ASHELL_POSIX_PROFILE="]) { reply(EINVAL, 0); return; }
    ashell_process_grant_slot slots[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
    size_t count;
    int directory;
    error = ashell_decode_exact_process_grant(descriptors, handles, slots, &count, &directory);
    if (error || count != 3 || directory < 0) { reply(error ?: EINVAL, 0); return; }
    int streams[3];
    for (int i = 0; i < 3; i++) {
        int flags = ASHELL_GRANT_ACCESS_EXPLICIT | (i == 0 ? ASHELL_GRANT_READ : ASHELL_GRANT_WRITE);
        if (slots[i].descriptor.slot != i || slots[i].descriptor.flags != flags) {
            reply(EINVAL, 0);
            return;
        }
        streams[i] = slots[i].descriptor.fd;
    }
    int status = 0;
    error = ashell_host_run_compiler_with_lease(command.UTF8String, argv, envp, streams, directory, &status, lease);
    reply(error, status);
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
    [self prepareChild:request command:command cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate indexed:nil setup:NULL reply:reply];
}
- (void)prepareIndexedChildV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image continuation:(NSFileHandle *)continuation cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (arguments.count < 2 || !descriptors || !handles || !image || !continuation) { reply(EINVAL, nil, nil); return; }
    if (arguments.count > 256) { reply(E2BIG, nil, nil); return; }
    [self prepareChild:request command:@"wasmkit-indexed-root" cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate indexed:^(id<AShellPaneWire> proxy, NSData *cwdBookmark, NSData *home, NSData *documents, NSArray<NSData *> *bookmarks, NSString *probe, NSArray<NSString *> *environment, PaneAdopt adopt) {
        [proxy prepareIndexedWasmKitV1:request arguments:arguments descriptors:descriptors handles:handles image:image continuation:continuation cwd:cwdBookmark home:home documents:documents bookmarks:bookmarks probe:probe env:environment cols:cols rows:rows tty:tty separateStderr:separate reply:adopt];
    } setup:NULL reply:reply];
}
- (void)prepareIndexedSpawnChildV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    [self prepareIndexedSpawnChild:request arguments:arguments descriptors:descriptors handles:handles image:image
                             setup:NULL cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate reply:reply];
}
- (void)prepareIndexedSpawnChildWithSetupV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image setup:(NSData *)setup cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    uint32_t words[AShellSpawnSetupWords];
    if (setup.length != sizeof(words)) { reply(EINVAL, nil, nil); return; }
    [setup getBytes:words length:sizeof(words)];
    if (words[0] > AShellSpawnNewSession || words[1] > INT_MAX ||
        (words[0] != AShellSpawnSetGroup && words[1])) { reply(EINVAL, nil, nil); return; }
    [self prepareIndexedSpawnChild:request arguments:arguments descriptors:descriptors handles:handles image:image
                             setup:words cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate reply:reply];
}
- (void)prepareIndexedSpawnChild:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image setup:(const uint32_t *)setup cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (arguments.count < 2 || !descriptors || !handles || !image) { reply(EINVAL, nil, nil); return; }
    if (arguments.count > 256) { reply(E2BIG, nil, nil); return; }
    [self prepareChild:request command:@"wasmkit-indexed-root" cwd:cwd env:env cols:cols rows:rows tty:tty separateStderr:separate indexed:^(id<AShellPaneWire> proxy, NSData *cwdBookmark, NSData *home, NSData *documents, NSArray<NSData *> *bookmarks, NSString *probe, NSArray<NSString *> *environment, PaneAdopt adopt) {
        [proxy prepareIndexedSpawnPaneV1:request arguments:arguments descriptors:descriptors handles:handles image:image cwd:cwdBookmark home:home documents:documents bookmarks:bookmarks probe:probe env:environment cols:cols rows:rows tty:tty separateStderr:separate reply:adopt];
    } setup:setup reply:reply];
}
- (void)prepareNativeSpawnChildV1:(NSUUID *)request command:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles env:(NSArray<NSString *> *)env reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
    if (!request || !command.length || !arguments.count || !descriptors || !handles) { reply(EINVAL, nil, nil); return; }
    if (arguments.count > 256) { reply(E2BIG, nil, nil); return; }
    int error = ashell_decode_native_spawn_environment(env, NULL);
    if (error) { reply(error, nil, nil); return; }
    ashell_process_grant_slot slots[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
    size_t count = 0;
    int directory = -1;
    error = ashell_decode_native_spawn_grant(descriptors, handles, slots, &count, &directory);
    if (error) { reply(error, nil, nil); return; }
    char path[PATH_MAX];
    if (fcntl(directory, F_GETPATH, path) < 0) { reply(errno, nil, nil); return; }
    NSString *cwd = [NSString stringWithUTF8String:path];
    if (!cwd) { reply(EILSEQ, nil, nil); return; }
    // Bootstrap bookmarks from the host or parent lease. The guest environment
    // is passed separately and becomes visible only when the command starts.
    const char *homePath = getenv("HOME");
    NSString *hostHome = self.leaseHome ?: (homePath ? [NSString stringWithUTF8String:homePath] : nil) ?: NSHomeDirectory();
    [self prepareChild:request command:command cwd:cwd env:@[[@"HOME=" stringByAppendingString:hostHome]]
                  cols:80 rows:24 tty:NO separateStderr:NO indexed:^(id<AShellPaneWire> proxy, NSData *cwdBookmark, NSData *home, NSData *documents, NSArray<NSData *> *bookmarks, NSString *probe, NSArray<NSString *> *environment, PaneAdopt adopt) {
        [proxy prepareNativeSpawnPaneV1:request command:command arguments:arguments descriptors:descriptors handles:handles
                                    cwd:cwdBookmark home:home documents:documents bookmarks:bookmarks probe:probe env:env reply:adopt];
    } setup:NULL reply:reply];
}
- (void)prepareChild:(NSUUID *)request command:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate indexed:(IndexedPrepare)indexed setup:(const uint32_t *)setup reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply {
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
    [self ensureProcessDomain];
    ProcessDomain *domain = self.processDomain;
    LogicalProcess *caller = self.process;
    LogicalProcess *process = [LogicalProcess new];
    int processError = EAGAIN;
    @synchronized (domain) {
        if (caller.admitted) {
            // The scene PID comes from ios_system, outside the broker allocator.
            do { process.pid = reserve_process_id(); }
            while (process.pid && [domain.processes objectForKey:@(process.pid)]);
            process.parentPID = caller.pid;
            process.group = caller.group;
            process.session = caller.session;
            process.creationMask = caller.creationMask;
            process.spawnSignalMask = caller.spawnSignalMask;
            process.spawnSignalIgnored = caller.spawnSignalIgnored;
            if (process.pid) {
                processError = 0;
                if (setup) {
                    if (setup[0] == AShellSpawnNewSession) {
                        process.group = process.session = process.pid;
                    } else if (setup[0] == AShellSpawnSetGroup) {
                        int group = (int)setup[1] ?: process.pid;
                        if (group != process.pid && ![domain hasGroup:group inSession:caller.session]) processError = EPERM;
                        else process.group = group;
                    }
                    process.spawnSignalMask = (uint64_t)setup[2] | ((uint64_t)setup[3] << 32);
                    process.spawnSignalIgnored = (uint64_t)setup[4] | ((uint64_t)setup[5] << 32);
                }
                if (!processError) [domain.processes setObject:process forKey:@(process.pid)];
            }
        }
    }
    if (processError) {
        @synchronized (self) { child.admissionError = processError; }
        reply(processError, nil, nil);
        return;
    }
    @synchronized (self) { child.process = process; }
    __weak SpawnBroker *owner = self;
    __weak BrokerChild *reserved = child;
    int (^claim)(void) = ^int {
        SpawnBroker *broker = owner;
        BrokerChild *entry = reserved;
        if (!broker || !entry) return ESRCH;
        @synchronized (broker) {
            if (broker.children[token] != entry || !entry.dispatchRequested) return ESRCH;
            @synchronized (broker.processDomain) { entry.process.admitted = YES; }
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
        error = remote_pane_start(command.UTF8String, cwd.fileSystemRepresentation, cols, rows, values, &options, &fd, &job, request, claim, domain, process, indexed);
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
                if (consume) @synchronized (self.processDomain) { child.process.admitted = NO; }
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
    BOOL guestSignal = signal == SIGSTOP || signal == SIGTSTP || signal == SIGCONT;
    if (signal != 0 && signal != SIGINT && signal != SIGTERM && !guestSignal) { reply(ENOTSUP); return; }
    if (self.leaseRequest && self.leaseConnection != NSXPCConnection.currentConnection) { reply(ESRCH); return; }
    BrokerChild *child = request ? [self child:request.UUIDString] : nil;
    if (!child.tracked) { reply(ESRCH); return; }
    RemotePane *pane = (__bridge RemotePane *)child.job;
    if (guestSignal) {
        int result;
        @synchronized (pane.guestJobLock) {
            result = guest_job_control(pane, signal);
        }
        reply(result);
        return;
    }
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
        reply(result == AShellPaneSignalQueued ? 0 : result);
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
- (void)releaseChild:(NSString *)token {
    // Keep the final reference outside the ledger lock while the worker retires.
    __attribute__((objc_precise_lifetime)) BrokerChild *child;
    @synchronized (self) {
        child = self.children[token];
        @synchronized (self.processDomain) { child.process.admitted = NO; }
        [self.children removeObjectForKey:token];
    }
}
@end



int ashell_pane_capacity(void) { return ashell_extension_capacity(); }

int ashell_pane_spawn(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, int *fd_out, void **job_out) {
    ashell_pane_options options = {.size = sizeof(options), .tty = 1};
    return ashell_pane_spawn_ex(command, cwd, cols, rows, envp, &options, fd_out, job_out);
}
int ashell_pane_spawn_ex(const char *command, const char *cwd, unsigned cols, unsigned rows, const char *const *envp, ashell_pane_options *options, int *fd_out, void **job_out) {
    return remote_pane_start(command, cwd, cols, rows, envp, options, fd_out, job_out, nil, nil, nil, nil, nil);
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
                             NSUUID *request, int (^claim)(void), ProcessDomain *domain, LogicalProcess *process, IndexedPrepare indexed) {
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
        // An absolute container-root bookmark can resolve to the extension's
        // own home. Reuse the Documents-relative grant after a bare cd.
        NSData *homeBookmark = [homeURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:documentsURL error:&bookmarkFailure];
        BOOL atHome = [cwdURL.path.stringByResolvingSymlinksInPath isEqualToString:homeURL.path.stringByResolvingSymlinksInPath];
        NSData *cwdBookmark = homeBookmark;
        if (homeBookmark && !atHome) {
            cwdBookmark = [cwdURL bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure];
        }
        NSData *documentsBookmark = cwdBookmark ? [documentsURL
            bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:&bookmarkFailure] : nil;
        if (!cwdBookmark || !homeBookmark || !documentsBookmark) {
            os_log_error(ashell_worker_log(), "Shell pane directory bookmark failed: %{public}@", bookmarkFailure);
            return [bookmarkFailure.domain isEqualToString:NSPOSIXErrorDomain] ? (int)bookmarkFailure.code : EIO;
        }
        // ios_system expands ~name before the command reaches the worker, so
        // ~cloud/file arrives as a path outside HOME and cwd. Grant the host's
        // bookmarked folders as well; skip any that cannot be bookmarked now.
        NSMutableArray<NSData *> *bookmarks = [NSMutableArray array];
        // An indexed child can exec a script after fork. Grant just the
        // executable scripts, never Library or a guest-supplied HOME.
        if (indexed) {
            NSString *bin = installed_script_bin(NSHomeDirectory());
            NSArray *entries = bin ? [NSFileManager.defaultManager contentsOfDirectoryAtPath:bin error:nil] : nil;
            // Anchor the lookup in the app home. Neither Library nor bin
            // may turn into a symlink between enumeration and validation.
            int homeFD = bin ? open(NSHomeDirectory().fileSystemRepresentation, O_RDONLY | O_DIRECTORY | O_CLOEXEC) : -1;
            if (homeFD >= 0) {
                for (NSString *entry in entries) {
                    NSString *file = [bin stringByAppendingPathComponent:entry];
                    NSString *relative = [@"Library/bin" stringByAppendingPathComponent:entry];
                    int fd = openat(homeFD, relative.fileSystemRepresentation, O_RDONLY | O_NOFOLLOW_ANY | O_NONBLOCK | O_CLOEXEC);
                    if (fd < 0) continue;
                    const char *option;
                    NSData *bookmark = script_interpreter(file, YES, NO, fd, &option) ? script_bookmark(file, fd) : nil;
                    close(fd);
                    if (bookmark) [bookmarks addObject:bookmark];
                }
                close(homeFD);
            }
        }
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
            // Pane callers expect ENOSPC. Indexed children need a retryable
            // process-limit error, without masking real storage failures.
            if (indexed && error == ENOSPC && [failure.userInfo[@"AShellWorkerCapacityExceeded"] boolValue])
                error = EAGAIN;
            if (failure) os_log_error(ashell_worker_log(), "Shell extension launch failed: %{public}@", failure);
            dispatch_semaphore_signal(ready);
        });
        dispatch_semaphore_wait(ready, DISPATCH_TIME_FOREVER);
        if (error) return error;
        __weak RemotePane *weak = pane;
        bool interactiveRoot = !request && options->tty && !options->separate_stderr && ashell_pane_secret_input_fd(options) < 0;
        NSUUID *interactiveRequest = interactiveRoot ? NSUUID.UUID : nil;
        NSXPCConnection *connection = pane.connection;
        __weak SpawnBroker *workerBroker = (SpawnBroker *)connection.exportedObject;
        __weak SpawnBroker *terminalOwner = interactiveRoot ? workerBroker : nil;
        __weak NSXPCConnection *peer = connection;
        void (^controlLost)(void) = ^{
            RemotePane *lost = weak;
            lost.interrupted = YES;
            [workerBroker cancelHostCompilerRequests];
            ProcessDomain *terminalDomain = terminalOwner.processDomain;
            if (terminalDomain) @synchronized (terminalDomain) { terminalDomain.terminalStreams = nil; }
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
            lease.leaseHome = home;
            lease.leaseRequest = request;
            lease.claimLease = claim;
            lease.processDomain = domain;
            lease.process = process;
        }
        pane.connection.remoteObjectInterface = ashell_pane_wire_interface();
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
        if (indexed) {
            indexed(pane.proxy, cwdBookmark, homeBookmark, documentsBookmark, bookmarks, pane.probeDirectory, env, adopt);
        } else if (request) {
            [pane.proxy preparePaneV1:request command:@(command) cwd:cwdBookmark home:homeBookmark documents:documentsBookmark bookmarks:bookmarks probe:pane.probeDirectory env:env cols:cols rows:rows tty:options->tty != 0 separateStderr:separate stockSSH:ashell_stock_ssh_enabled() reply:adopt];
        } else if (interactiveRoot) {
            [pane.proxy prepareInteractivePaneV1:interactiveRequest command:@(command) cwd:cwdBookmark home:homeBookmark documents:documentsBookmark bookmarks:bookmarks probe:pane.probeDirectory env:env cols:cols rows:rows stockSSH:ashell_stock_ssh_enabled() reply:adopt];
            if (!error && (workerPID <= 0 || connection.processIdentifier != workerPID || ![terminalOwner isKindOfClass:SpawnBroker.class])) error = EPROTO;
            if (!error) {
                terminalOwner.leaseConnection = connection;
                terminalOwner.leaseRequest = interactiveRequest;
                error = EPIPE;
                __block BOOL logicalTerminal = NO;
                [pane.proxy copyLogicalTerminalV1:interactiveRequest reply:^(int status, NSFileHandle *input, NSFileHandle *output) {
                    if (status == ENOTTY) error = 0; // Preserve kernel tty fallback.
                    else if (status) error = status;
                    else if (input && output) logicalTerminal = !(error = [terminalOwner registerTerminal:fd input:input.fileDescriptor output:output.fileDescriptor]);
                    else error = EPROTO;
                }];
                if (!error) {
                    error = EPIPE;
                    [pane.proxy commitInteractivePaneV1:interactiveRequest reply:^(int status) { error = status; }];
                }
                if (!error && logicalTerminal) pane.terminalRequest = interactiveRequest;
            }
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
            [workerBroker cancelHostCompilerRequests];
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
// A logical terminal has no kernel tty to raise SIGHUP when its pane closes.
// Deliver it before the worker is retired and give the command a short window
// to clean up; the wait ends early when the pane's output hangs up.
static void hangup_logical_terminal(RemotePane *pane) {
    NSUUID *request = pane.terminalRequest;
    if (!request || pane.executorExit) return;
    __block int result = EPIPE;
    [pane.proxy signalPaneV1:request signal:SIGHUP reply:^(int status) { result = status; }];
    if (result || !pane.output) return;
    struct pollfd stream = {.fd = pane.output.fileDescriptor, .events = 0};
    struct timespec now, deadline;
    clock_gettime(CLOCK_MONOTONIC, &deadline);
    deadline.tv_nsec += 250 * 1000 * 1000;
    if (deadline.tv_nsec >= 1000000000) { deadline.tv_sec++; deadline.tv_nsec -= 1000000000; }
    for (;;) {
        clock_gettime(CLOCK_MONOTONIC, &now);
        long remaining = (deadline.tv_sec - now.tv_sec) * 1000 + (deadline.tv_nsec - now.tv_nsec) / 1000000;
        if (remaining <= 0 || poll(&stream, 1, (int)remaining) != -1 || errno != EINTR) break;
    }
}
int ashell_pane_cancel(void *job) {
    RemotePane *pane = (__bridge RemotePane *)job;
    if (!pane) return EINVAL;
    pane.cancelled = YES;
    pane.interrupted = YES;
    [(SpawnBroker *)pane.connection.exportedObject cancelHostCompilerRequests];
    hangup_logical_terminal(pane);
    [pane.proxy terminate:^{}];
    ashell_extension_disconnect(pane.connection);
    return 0;
}
void ashell_pane_release(void *job) {
    if (!job) return;
    RemotePane *pane = (__bridge_transfer RemotePane *)job;
    [(SpawnBroker *)pane.connection.exportedObject cancelHostCompilerRequests];
    if (!pane.cancelled) hangup_logical_terminal(pane);
    [pane.proxy releasePane];
    [pane.proxy terminate:^{}];
    ashell_extension_disconnect(pane.connection);
}

NSObject<AShellSpawnBrokerWire> *ashell_spawn_broker(void) { return [SpawnBroker new]; }

// A noninteractive make recipe can use the compiler without an indexed job lease.
NSObject<AShellSpawnBrokerWire> *ashell_worker_spawn_broker(NSXPCConnection *connection) {
    SpawnBroker *broker = [SpawnBroker new];
    broker.compilerConnection = connection;
    return broker;
}

// ios_system runs a command on its own thread. Its queries and forks must use
// one process domain so the child inherits the group Bash saw at startup.
static NSObject<AShellSpawnBrokerWire> *sceneBroker(void) {
    pid_t pid = hostCommandPid();
    if (pid <= 0) return nil;
    NSMutableDictionary *thread = NSThread.currentThread.threadDictionary;
    SpawnBroker *broker = thread[@"AShellSceneBroker"];
    if (broker.commandPID != pid) {
        broker = [SpawnBroker new];
        broker.commandPID = pid;
        thread[@"AShellSceneBroker"] = broker;
    }
    return broker;
}

// WasmKit has already resolved the guest slot. Only streams held by the
// current command may use the scene terminal or its logical process group.
extern int ashell_scene_wasm_tty(int, int, int, void *) __attribute__((weak_import));

__attribute__((used, visibility("default")))
int ashell_process_tty_v1(int fd, int operation, int value, void *attributes) {
    if (operation < AShellTTYGetAttributes || operation > AShellTTYSetGroup) return -EINVAL;
    int status = ashell_scene_wasm_tty ? ashell_scene_wasm_tty(fd, operation, value, attributes) : -ENOTTY;
    uint64_t device = UINT64_MAX; // The scene has no Darwin device number.
    if (status == -ENOTTY)
        status = ashell_terminal_attributes(fd, operation, value, attributes, &device);
    if (status || operation < AShellTTYGetGroup) return status;
    id<AShellSpawnBrokerWire> broker = sceneBroker();
    if (!broker) return -ENOTTY;
    __block int result = -EPIPE;
    [broker foregroundGroupV1:operation device:device group:value reply:^(int group) { result = group; }];
    return result;
}
