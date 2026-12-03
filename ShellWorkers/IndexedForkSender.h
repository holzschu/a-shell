#pragma once
#import "PaneWire.h"
#include "ProcessGrantWire.h"

// Shared by the host and the extension. The worker passes its synchronous
// XPC proxy; a command running in the host passes a local broker instead.
@interface BrokerRemoteChild : NSObject
@property(nonatomic, strong) id<AShellSpawnBrokerWire> broker;
@property(nonatomic, copy) NSString *token;
@property(nonatomic, strong) NSFileHandle *output;
@property(nonatomic, strong) NSFileHandle *errors;
@end
@implementation BrokerRemoteChild
- (void)dealloc { if (_token) [_broker releaseChild:_token]; }
@end

static int submit_indexed_fork(id<AShellSpawnBrokerWire> broker,
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, int continuation, void **job, int *pid) {
    if (job) *job = NULL;
    if (pid) *pid = 0;
    if (!job || !pid || !argv || !argv[0] || !argv[1] || !cwd || cwd[0] != '/') return EINVAL;
    @autoreleasepool {
        if (!broker) return ENOTSUP;
        NSMutableArray<NSString *> *arguments = [NSMutableArray new];
        NSMutableArray<NSString *> *environment = [NSMutableArray new];
        for (size_t i = 0; argv[i]; i++) {
            if (i == 256) return E2BIG;
            NSString *value = [NSString stringWithUTF8String:argv[i]];
            if (!value) return EILSEQ;
            [arguments addObject:value];
        }
        for (size_t i = 0; envp && envp[i]; i++) {
            if (i == 256) return E2BIG;
            NSString *value = [NSString stringWithUTF8String:envp[i]];
            if (!value) return EILSEQ;
            [environment addObject:value];
        }
        NSString *path = [NSString stringWithUTF8String:cwd];
        if (!path) return EILSEQ;
        if (fcntl(image, F_GETFD) < 0 || fcntl(continuation, F_GETFD) < 0) return errno;
        NSData *metadata = nil;
        NSArray<NSFileHandle *> *handles = nil;
        int error = ashell_encode_exact_process_grant(slots, count, directory, &metadata, &handles);
        if (error) return error;
        NSFileHandle *heldImage = [[NSFileHandle alloc] initWithFileDescriptor:image closeOnDealloc:NO];
        NSFileHandle *heldContinuation = [[NSFileHandle alloc] initWithFileDescriptor:continuation closeOnDealloc:NO];
        NSUUID *request = NSUUID.UUID;
        BrokerRemoteChild *child = [BrokerRemoteChild new];
        child.broker = broker;
        child.token = request.UUIDString;
        __block int result = EPIPE;
        [broker prepareIndexedChildV1:request arguments:arguments descriptors:metadata handles:handles image:heldImage
                          continuation:heldContinuation cwd:path env:environment cols:80 rows:24 tty:NO separateStderr:NO
                                 reply:^(int code, NSFileHandle *output, NSFileHandle *errors) {
            result = code ?: (output ? 0 : EPROTO);
            child.output = output;
            child.errors = errors;
        }];
        // Release sender duplicates before commit, so they cannot keep a pipe alive.
        for (NSFileHandle *handle in handles) [handle closeFile];
        if (result) return result;
        // A lost identity reply must not turn a committed fork into a failure.
        // Fetch the reserved ID before allowing the parked child to run.
        __block int childPID = -EPIPE;
        [broker reservedChildProcessIDV1:request reply:^(int value) { childPID = value; }];
        if (childPID <= 0) return childPID < 0 ? -childPID : EPROTO;
        // The broker commits a request at most once. Retry a missing reply
        // using the same request, never by preparing a second child.
        result = EPIPE;
        __block BOOL commitReplied = NO;
        for (int attempt = 0; attempt < 2 && !commitReplied; attempt++) {
            [broker commitChildV1:request reply:^(int code) { result = code; commitReplied = YES; }];
        }
        if (result) {
            [broker childAdmissionV1:request reply:^(int code, int decision) {
                if (!code && decision == AShellChildCommitted) result = 0;
            }];
        }
        if (result) return result;
        *pid = childPID;
        *job = (__bridge_retained void *)child;
        return 0;
    }
}

// Poll the scoped receipt without consuming it. The broker returns a command
// status here; only reap_indexed_fork returns the raw POSIX wait status.
static int poll_indexed_fork(void *job, int *status) {
    if (!job || !status) return -EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = -EPIPE;
    [child.broker pollChild:child.token reply:^(int code, int waitStatus) {
        result = code;
        if (code == 1) *status = waitStatus;
    }];
    return result;
}

static int reap_indexed_fork(void *job, int *status) {
    if (!job || !status) return -EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    __block int result = -EPIPE;
    [child.broker reapChildV1:[[NSUUID alloc] initWithUUIDString:child.token] reply:^(int code, int waitStatus) {
        result = code;
        if (code == 1) *status = waitStatus;
    }];
    return result;
}

static void release_indexed_fork(void *job) {
    if (job) CFRelease(job);
}
