#pragma once
#import "PaneWire.h"
#include "ProcessGrantWire.h"
#include <stdint.h>
#include <string.h>
#include "ProcessWindow.h"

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

static int submit_indexed_child(id<AShellSpawnBrokerWire> broker, BOOL spawn, NSString *stock,
        const char *const *argv, const char *cwd, const char *const *envp,
        const ashell_process_grant_slot *slots, size_t count, int directory,
        int image, int continuation, const uint32_t *setup, void **job, int *pid) {
    if (job) *job = NULL;
    if (pid) *pid = 0;
    if (!job || !pid || !argv || !argv[0] || (!stock && (!argv[1] || !cwd || cwd[0] != '/'))) return EINVAL;
    @autoreleasepool {
        if (!broker) return ENOTSUP;
        NSMutableArray<NSString *> *arguments = [NSMutableArray new];
        NSMutableArray<NSString *> *environment = [NSMutableArray new];
        for (size_t i = 0; argv[i]; i++) {
            if (i == 256) return E2BIG;
            NSString *value = ashell_process_string(argv[i], strlen(argv[i]));
            if (!value) return EILSEQ;
            [arguments addObject:value];
        }
        size_t entryLimit = stock ? ASHELL_NATIVE_SPAWN_ENV_ENTRY_LIMIT : 256;
        size_t remaining = stock ? ASHELL_NATIVE_SPAWN_ENV_BYTE_LIMIT : SIZE_MAX;
        for (size_t i = 0; envp && envp[i]; i++) {
            if (i == entryLimit) return E2BIG;
            size_t length = strnlen(envp[i], remaining);
            if (length == remaining) return E2BIG;
            NSString *value = ashell_process_string(envp[i], length);
            if (!value) return EILSEQ;
            [environment addObject:value];
            remaining -= length + 1;
        }
        AShellProcessWindow window = ashell_process_window(envp);
        NSString *path = stock ? nil : [NSString stringWithUTF8String:cwd];
        if (!stock && !path) return EILSEQ;
        if (!stock && (fcntl(image, F_GETFD) < 0 || (!spawn && fcntl(continuation, F_GETFD) < 0))) return errno;
        NSData *metadata = nil;
        NSArray<NSFileHandle *> *handles = nil;
        int error = ashell_encode_exact_process_grant(slots, count, directory, &metadata, &handles);
        if (error) return error;
        NSUUID *request = NSUUID.UUID;
        BrokerRemoteChild *child = [BrokerRemoteChild new];
        child.broker = broker;
        child.token = request.UUIDString;
        __block int result = EPIPE;
        void (^prepared)(int, NSFileHandle *, NSFileHandle *) = ^(int code, NSFileHandle *output, NSFileHandle *errors) {
            result = code ?: (output ? 0 : EPROTO);
            child.output = output;
            child.errors = errors;
        };
        if (stock) {
            [broker prepareNativeSpawnChildV1:request command:stock arguments:arguments descriptors:metadata
                                       handles:handles env:environment reply:prepared];
        } else {
            NSFileHandle *heldImage = [[NSFileHandle alloc] initWithFileDescriptor:image closeOnDealloc:NO];
            if (setup) {
                NSData *words = [NSData dataWithBytes:setup length:AShellSpawnSetupWords * sizeof(*setup)];
                [broker prepareIndexedSpawnChildWithSetupV1:request arguments:arguments descriptors:metadata handles:handles image:heldImage
                                                       setup:words cwd:path env:environment cols:window.columns rows:window.rows tty:NO separateStderr:NO reply:prepared];
            } else if (spawn) {
                [broker prepareIndexedSpawnChildV1:request arguments:arguments descriptors:metadata handles:handles image:heldImage
                                                cwd:path env:environment cols:window.columns rows:window.rows tty:NO separateStderr:NO reply:prepared];
            } else {
                NSFileHandle *heldContinuation = [[NSFileHandle alloc] initWithFileDescriptor:continuation closeOnDealloc:NO];
                [broker prepareIndexedChildV1:request arguments:arguments descriptors:metadata handles:handles image:heldImage
                                  continuation:heldContinuation cwd:path env:environment cols:window.columns rows:window.rows tty:NO separateStderr:NO reply:prepared];
            }
        }
        // Release sender duplicates before commit, so they cannot keep a pipe alive.
        for (NSFileHandle *handle in handles) [handle closeFile];
        if (result) return result;
        // A lost identity reply must not turn a committed child into a failure.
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

static const char *native_stock_spawn_path(const char *path) {
    // Resolve the conventional shell path through the registered placeholder.
    return path && strcmp(path, "/bin/sh") == 0 ? "sh" : path;
}

__attribute__((used, visibility("default"))) int ashell_wasi_check_stock_command(const char *path) {
    @autoreleasepool {
        return ashell_stock_spawn_name(native_stock_spawn_path(path)) ? 0 : ENOENT;
    }
}

static int submit_native_stock(id<AShellSpawnBrokerWire> broker, const char *path, int cwd, int root,
        const char *const *argv, const char *const *envp, const int streams[3], void **job, int *pid) {
    if (job) *job = NULL;
    if (pid) *pid = 0;
    if (!job || !pid || !streams) return EINVAL;
    @autoreleasepool {
        NSString *name = nil;
        NSString *script __attribute__((objc_precise_lifetime)) = nil;
        NSMutableData *storage __attribute__((objc_precise_lifetime)) = nil;
        int error = ashell_stock_arguments(native_stock_spawn_path(path), argv, &name, &script, &storage);
        if (error) return error;
        ashell_process_grant_slot slots[] = {
            {{streams[0], 0, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_READ}, NULL},
            {{streams[1], 1, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
            {{streams[2], 2, ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
            {{root, INT_MAX, ASHELL_GRANT_DIRECTORY}, "/"},
        };
        if (cwd < 0) return EBADF;
        for (int i = 0; i < 3; i++) {
            int flags = fcntl(streams[i], F_GETFL);
            if (flags < 0) return errno;
            if ((flags & O_ACCMODE) == (i == 0 ? O_WRONLY : O_RDONLY)) return EBADF;
        }
        return submit_indexed_child(broker, NO, name,
            storage ? (const char *const *)storage.bytes : argv, NULL, envp,
            slots, root < 0 ? 3 : 4, cwd, -1, -1, NULL, job, pid);
    }
}

__attribute__((used, visibility("default"))) int ashell_wasi_reap_stock(void *job, int *status) {
    return reap_indexed_fork(job, status);
}

static int signal_indexed_child(void *job, int signal) {
    if (!job) return EINVAL;
    BrokerRemoteChild *child = (__bridge BrokerRemoteChild *)job;
    // A scene command calls the local broker, which forwards signals
    // asynchronously so an outstanding signal cannot stall its XPC queue.
    dispatch_semaphore_t replied = dispatch_semaphore_create(0);
    __block int result = EPIPE;
    [child.broker signalChildV1:[[NSUUID alloc] initWithUUIDString:child.token] signal:signal reply:^(int code) {
        result = code;
        dispatch_semaphore_signal(replied);
    }];
    if (dispatch_semaphore_wait(replied, dispatch_time(DISPATCH_TIME_NOW, 2 * NSEC_PER_SEC))) return EPIPE;
    return result;
}

__attribute__((used, visibility("default"))) int ashell_worker_signal_indexed_fork(void *job, int signal) {
    return signal_indexed_child(job, signal);
}

__attribute__((used, visibility("default"))) int ashell_wasi_signal_stock(void *job, int signal) {
    return signal_indexed_child(job, signal);
}

__attribute__((used, visibility("default"))) void ashell_wasi_release_stock(void *job) {
    release_indexed_fork(job);
}
