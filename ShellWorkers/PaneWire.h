#import <Foundation/Foundation.h>
#import <objc/runtime.h>

NSString *ashell_stock_command_name(const char *path);
NSString *ashell_stock_spawn_name(const char *path);
int ashell_stock_arguments(const char *path, const char *const *argv, NSString **command,
                           NSString **script, NSMutableData **storage);
void ashell_register_stock_wasm3(void);

// One connection owns one real process and one existing native pane handle.
@protocol AShellPaneWire
- (void)spawn:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr secretInput:(NSFileHandle *)secretInput stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)preparePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)prepareIndexedWasmKitV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image continuation:(NSFileHandle *)continuation cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)prepareIndexedSpawnPaneV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separateStderr reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)prepareNativeSpawnPaneV1:(NSUUID *)request command:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)commitTrackedPaneV1:(NSUUID *)request completion:(NSFileHandle *)writer reply:(void (^)(int))reply;
// Copy the logical input/output identities before the owning lease is committed.
- (void)copyLogicalTerminalV1:(NSUUID *)request reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareInteractivePaneV1:(NSUUID *)request command:(NSString *)command cwd:(NSData *)cwd home:(NSData *)home documents:(NSData *)documents bookmarks:(NSArray<NSData *> *)bookmarks probe:(NSString *)probe env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows stockSSH:(BOOL)stockSSH reply:(void (^)(int, NSFileHandle *, NSFileHandle *, int))reply;
- (void)commitInteractivePaneV1:(NSUUID *)request reply:(void (^)(int))reply;
// Observe or request a cooperative pause on the owning committed guest lease.
// SIGCONT returns whether the guest was parked when the pause was cleared.
- (void)guestJobControlV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int, BOOL))reply;
// A queued guest signal succeeds without acknowledging executor termination.
- (void)signalPaneV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply;
- (void)poll:(void (^)(int, int))reply;
- (void)pollUsage:(void (^)(int, int, NSData *))reply;
- (void)resize:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply;
- (void)closeInput:(void (^)(int))reply;
- (void)controlSFTPEscape:(BOOL)interrupt reply:(void (^)(BOOL))reply;
- (void)interrupt:(void (^)(int))reply;
- (void)releasePane;
// The worker exits instead of replying; synchronous callers observe XPC loss.
- (void)terminate:(void (^)(void))reply;
@end

static inline NSXPCInterface *ashell_pane_wire_interface(void) {
    NSXPCInterface *wire = [NSXPCInterface interfaceWithProtocol:@protocol(AShellPaneWire)];
    SEL indexed = @selector(prepareIndexedWasmKitV1:arguments:descriptors:handles:image:continuation:cwd:home:documents:bookmarks:probe:env:cols:rows:tty:separateStderr:reply:);
    NSSet *strings = [NSSet setWithArray:@[NSArray.class, NSString.class]];
    NSSet *file = [NSSet setWithObject:NSFileHandle.class];
    NSSet *folders = [NSSet setWithArray:@[NSArray.class, NSData.class]];
    [wire setClasses:strings forSelector:indexed argumentIndex:1 ofReply:NO];
    [wire setClasses:folders forSelector:indexed argumentIndex:9 ofReply:NO];
    [wire setClasses:strings forSelector:indexed argumentIndex:11 ofReply:NO];
    [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:indexed argumentIndex:3 ofReply:NO];
    [wire setClasses:file forSelector:indexed argumentIndex:4 ofReply:NO];
    [wire setClasses:file forSelector:indexed argumentIndex:5 ofReply:NO];
    SEL spawn = @selector(prepareIndexedSpawnPaneV1:arguments:descriptors:handles:image:cwd:home:documents:bookmarks:probe:env:cols:rows:tty:separateStderr:reply:);
    // The matched broker fixture can load older protocol metadata.
    if (protocol_getMethodDescription(@protocol(AShellPaneWire), spawn, YES, YES).name) {
        [wire setClasses:strings forSelector:spawn argumentIndex:1 ofReply:NO];
        [wire setClasses:folders forSelector:spawn argumentIndex:8 ofReply:NO];
        [wire setClasses:strings forSelector:spawn argumentIndex:10 ofReply:NO];
        [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:spawn argumentIndex:3 ofReply:NO];
        [wire setClasses:file forSelector:spawn argumentIndex:4 ofReply:NO];
    }
    SEL native = @selector(prepareNativeSpawnPaneV1:command:arguments:descriptors:handles:cwd:home:documents:bookmarks:probe:env:reply:);
    if (protocol_getMethodDescription(@protocol(AShellPaneWire), native, YES, YES).name) {
        [wire setClasses:strings forSelector:native argumentIndex:2 ofReply:NO];
        [wire setClasses:folders forSelector:native argumentIndex:8 ofReply:NO];
        [wire setClasses:strings forSelector:native argumentIndex:10 ofReply:NO];
        [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:native argumentIndex:4 ofReply:NO];
    }
    return wire;
}

NSObject<AShellPaneWire> *ashell_worker_service(void);

// The observer returns a raw status or one of these distinct outcomes.
enum { AShellExecutorDeathWithoutStatus = -1, AShellExecutorObservationExpired = -2 };
// The worker replies with this value or a nonnegative errno; the broker maps queued to success.
enum { AShellPaneSignalQueued = -1 };

// Committed records permission to run. Losing the lease before the runner
// receives it can leave no command effects and no reportable wait status.
enum { AShellChildPrepared = 1, AShellChildCommitted = 2 };
enum { ASHELL_BROKER_REQUEST_LIMIT = 128 };

enum {
    AShellProcessGetPID, AShellProcessGetParentPID, AShellProcessGetPGID,
    AShellProcessSetPGID, AShellProcessGetSID, AShellProcessSetSID,
    // Operation 6 is reserved for signaling.
    AShellProcessUmask = 7,
    AShellProcessSpawnSignalState = 11,
    // Worker root only: target 0, interest INT=1 and TERM=2. Returns and drains pending bits.
    // At exec commit the outgoing guest passes interest 0 to clear both masks before replacement.
    AShellProcessSignalPoll = 12,
    AShellProcessWaitJobEvent = 15,
};
// Same-bundle setup words: group kind, pgid, mask low/high, ignored low/high.
enum { AShellSpawnInheritGroup, AShellSpawnSetGroup, AShellSpawnNewSession };
enum { AShellSpawnSetupWords = 6 };
enum { AShellJobPeek = 2, AShellJobStopped = 4, AShellJobContinued = 8 };
enum { AShellTTYGetForegroundGroup = 2, AShellTTYSetForegroundGroup = 3 };

// A worker asks its owning host to allocate another isolated process.
@protocol AShellSpawnBrokerWire
// The broker records permission on the connection that owns this worker.
- (void)claimPaneCommitV1:(NSUUID *)request reply:(void (^)(int))reply;
// Fixed device; no path or open flags are accepted.
- (void)openNullDeviceV1:(int)access reply:(void (^)(int, NSFileHandle * _Nullable))reply;
// Full compiler only. The reply returns an errno followed by the plain exit status.
- (void)runHostCompilerV1:(NSString * _Nonnull)command arguments:(NSArray<NSString *> * _Nonnull)arguments descriptors:(NSData * _Nonnull)descriptors handles:(NSArray<NSFileHandle *> * _Nonnull)handles env:(NSArray<NSString *> * _Nonnull)env reply:(void (^ _Nonnull)(int, int))reply;
// A request identifies one admission within this scope. Release retires its receipt.
- (void)prepareChildV1:(NSUUID *)request command:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareIndexedChildV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image continuation:(NSFileHandle *)continuation cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareIndexedSpawnChildV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareIndexedSpawnChildWithSetupV1:(NSUUID *)request arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles image:(NSFileHandle *)image setup:(NSData *)setup cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)prepareNativeSpawnChildV1:(NSUUID *)request command:(NSString *)command arguments:(NSArray<NSString *> *)arguments descriptors:(NSData *)descriptors handles:(NSArray<NSFileHandle *> *)handles env:(NSArray<NSString *> *)env reply:(void (^)(int, NSFileHandle *, NSFileHandle *))reply;
- (void)commitChildV1:(NSUUID *)request reply:(void (^)(int))reply;
- (void)childAdmissionV1:(NSUUID *)request reply:(void (^)(int, int))reply;
// Nonblocking consume: 1 with raw wait status, 0 running, or negative errno.
- (void)reapChildV1:(NSUUID *)request reply:(void (^)(int, int))reply;
// Logical IDs are not Darwin PIDs. The adapter must resolve and validate a tty
// before sending its device identity to foregroundGroupV1.
// The sender learns this ID while the child is still parked. It may publish
// the ID to the guest only after the tracked commit has succeeded.
- (void)reservedChildProcessIDV1:(NSUUID *)request reply:(void (^)(int))reply;
- (void)childProcessIDV1:(NSUUID *)request reply:(void (^)(int))reply;
- (void)processControlV1:(int)operation target:(int)target value:(int)value reply:(void (^)(int))reply;
- (void)foregroundGroupV1:(int)operation device:(uint64_t)device group:(int)group reply:(void (^)(int))reply;
// Pass the actual descriptor; callers cannot self-assert a stream identity.
- (void)previewFileV1:(NSFileHandle *)file reply:(void (^)(int))reply;
- (void)streamTerminalV1:(NSFileHandle *)descriptor operation:(int)operation value:(int)value attributes:(NSData *)attributes reply:(void (^)(int, NSData *))reply;
// 0 probes the tracked lease. An interested indexed guest receives INT or TERM;
// otherwise TERM asks the executor to terminate.
// Indexed guests support cooperative SIGSTOP, SIGTSTP and SIGCONT.
- (void)signalChildV1:(NSUUID *)request signal:(int)signal reply:(void (^)(int))reply;
- (void)bookmarkedDirectory:(NSString * _Nonnull)path reply:(void (^ _Nonnull)(NSString * _Nonnull))reply;
- (void)spawnChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate secretInput:(NSFileHandle *)secretInput reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply;
- (void)spawnHostChild:(NSString *)command cwd:(NSString *)cwd env:(NSArray<NSString *> *)env cols:(unsigned)cols rows:(unsigned)rows tty:(BOOL)tty separateStderr:(BOOL)separate reply:(void (^)(int, NSString *, NSFileHandle *, NSFileHandle *))reply;
- (void)pollChild:(NSString *)token reply:(void (^)(int, int))reply;
- (void)pollChildUsage:(NSString *)token reply:(void (^)(int, int, NSData *))reply;
- (void)closeChildInput:(NSString *)token reply:(void (^)(int))reply;
- (void)cancelChild:(NSString *)token reply:(void (^)(int))reply;
- (void)resizeChild:(NSString *)token cols:(unsigned)cols rows:(unsigned)rows reply:(void (^)(int))reply;
- (void)interruptChild:(NSString *)token reply:(void (^)(int))reply;
- (void)releaseChild:(NSString *)token;
@end

static inline NSXPCInterface * _Nonnull ashell_spawn_broker_wire_interface(void) {
    NSXPCInterface *wire = [NSXPCInterface interfaceWithProtocol:@protocol(AShellSpawnBrokerWire)];
    // NSFileHandle is the declared reply class; no guest-supplied objects enter this selector.
    SEL indexed = @selector(prepareIndexedChildV1:arguments:descriptors:handles:image:continuation:cwd:env:cols:rows:tty:separateStderr:reply:);
    NSSet *strings = [NSSet setWithArray:@[NSArray.class, NSString.class]];
    NSSet *file = [NSSet setWithObject:NSFileHandle.class];
    [wire setClasses:strings forSelector:indexed argumentIndex:1 ofReply:NO];
    [wire setClasses:strings forSelector:indexed argumentIndex:7 ofReply:NO];
    [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:indexed argumentIndex:3 ofReply:NO];
    [wire setClasses:file forSelector:indexed argumentIndex:4 ofReply:NO];
    [wire setClasses:file forSelector:indexed argumentIndex:5 ofReply:NO];
    SEL spawn = @selector(prepareIndexedSpawnChildV1:arguments:descriptors:handles:image:cwd:env:cols:rows:tty:separateStderr:reply:);
    SEL spawnWithSetup = @selector(prepareIndexedSpawnChildWithSetupV1:arguments:descriptors:handles:image:setup:cwd:env:cols:rows:tty:separateStderr:reply:);
    const SEL spawnSelectors[] = {spawn, spawnWithSetup};
    for (unsigned i = 0; i < 2; i++) {
        SEL selector = spawnSelectors[i];
        if (!protocol_getMethodDescription(@protocol(AShellSpawnBrokerWire), selector, YES, YES).name) continue;
        [wire setClasses:strings forSelector:selector argumentIndex:1 ofReply:NO];
        [wire setClasses:strings forSelector:selector argumentIndex:6 + i ofReply:NO];
        [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:selector argumentIndex:3 ofReply:NO];
        [wire setClasses:file forSelector:selector argumentIndex:4 ofReply:NO];
    }
    SEL compiler = @selector(runHostCompilerV1:arguments:descriptors:handles:env:reply:);
    if (protocol_getMethodDescription(@protocol(AShellSpawnBrokerWire), compiler, YES, YES).name) {
        [wire setClasses:strings forSelector:compiler argumentIndex:1 ofReply:NO];
        [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:compiler argumentIndex:3 ofReply:NO];
        [wire setClasses:strings forSelector:compiler argumentIndex:4 ofReply:NO];
    }
    SEL native = @selector(prepareNativeSpawnChildV1:command:arguments:descriptors:handles:env:reply:);
    if (protocol_getMethodDescription(@protocol(AShellSpawnBrokerWire), native, YES, YES).name) {
        [wire setClasses:strings forSelector:native argumentIndex:2 ofReply:NO];
        [wire setClasses:strings forSelector:native argumentIndex:5 ofReply:NO];
        [wire setClasses:[NSSet setWithArray:@[NSArray.class, NSFileHandle.class]] forSelector:native argumentIndex:4 ofReply:NO];
    }
    return wire;
}

NSObject<AShellSpawnBrokerWire> * _Nonnull ashell_spawn_broker(void);
NSObject<AShellSpawnBrokerWire> * _Nonnull ashell_worker_spawn_broker(NSXPCConnection * _Nonnull connection);
