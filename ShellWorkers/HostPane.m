// Compile the same native runner in the app under a distinct public ABI.
#define ASHELL_HOST_PANE 1
#define ashell_pane_spawn ashell_host_pane_spawn
#define ashell_pane_spawn_ex ashell_host_pane_spawn_ex
#define ashell_pane_poll ashell_host_pane_poll
#define ashell_pane_poll_usage ashell_host_pane_poll_usage
#define ashell_pane_resize ashell_host_pane_resize
#define ashell_pane_close_stdin ashell_host_pane_close_stdin
#define ashell_pane_interrupt ashell_host_pane_interrupt
#define ashell_pane_cancel ashell_host_pane_cancel
#define ashell_pane_release ashell_host_pane_release
#include "HostPane.h"

@interface AShellHostCompilerLease () {
    @package
    BOOL _used, _cancelled;
    void *_registration;
}
@end

#include "NativePane.m"

@implementation AShellHostCompilerLease
- (void)cancel {
    @synchronized (self) {
        if (_cancelled) return;
        _cancelled = YES;
        // Stock cancellation marks this tree before asking its threads to stop.
        if (_registration) ashell_cancel_owned_streams(_registration);
    }
}
@end

static int copy_compiler_vector(const char *const *source, char ***target) {
    if (!source) return 0;
    size_t count = 0;
    while (source[count]) count++;
    char **copy = calloc(count + 1, sizeof(*copy));
    if (!copy) return ENOMEM;
    *target = copy;
    for (size_t i = 0; i < count; i++) {
        copy[i] = strdup(source[i]);
        if (!copy[i]) return ENOMEM;
    }
    return 0;
}

static int prepare_compiler_streams(pane_job *job, const int streams[3], int cwd) {
    const ashell_process_grant_slot slots[] = {
        {{.fd = streams[0], .slot = 0, .flags = ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_READ}, NULL},
        {{.fd = streams[1], .slot = 1, .flags = ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
        {{.fd = streams[2], .slot = 2, .flags = ASHELL_GRANT_ACCESS_EXPLICIT | ASHELL_GRANT_WRITE}, NULL},
    };
    int error = ashell_copy_exact_process_grant(slots, 3, cwd, &job->indexed_grant);
    if (error) return error;
    for (int i = 0; i < 3; i++) {
        int *fd = &job->indexed_grant.slots[i].descriptor.fd;
        job->streams[i] = fdopen(*fd, i == 0 ? "r" : "w");
        if (!job->streams[i]) return errno;
        *fd = -1; // The FILE now owns this duplicate.
        if (setvbuf(job->streams[i], NULL, _IONBF, 0)) return EIO;
    }
    return ashell_register_owned_streams(job->streams[0], job->streams[1], job->streams[2], &job->registration);
}

int ashell_host_run_compiler(const char *command, const char *const *argv,
                            const char *const *envp, const int streams[3], int cwd, int *status) {
    return ashell_host_run_compiler_with_lease(command, argv, envp, streams, cwd, status, nil);
}

int ashell_host_run_compiler_with_lease(const char *command, const char *const *argv,
                                       const char *const *envp, const int streams[3], int cwd, int *status,
                                       AShellHostCompilerLease *lease) {
    if (!command || !argv || !argv[0] || !streams || !status) return EINVAL;
    if (strcmp(command, "clang") && strcmp(command, "cc")) return ENOTSUP;
    if (cwd < 0) return EBADF;
    for (size_t i = 0; envp && envp[i]; i++) {
        const char *equals = strchr(envp[i], '=');
        if (!equals || equals == envp[i]) return EINVAL;
    }

    int (*check)(const char *) = dlsym(RTLD_DEFAULT, "ios_check_registered_worker_image");
    int (*start)(const char *, char *const []) = dlsym(RTLD_DEFAULT, "ios_start_registered_worker_root");
    if (!check || !start) return ENOTSUP;

    // The runner borrows the lease until joined, including all stream cleanup.
    __attribute__((objc_precise_lifetime)) AShellHostCompilerLease *owner = lease;
    if (owner) @synchronized (owner) {
        if (owner->_used) return EINVAL;
        owner->_used = YES;
        if (owner->_cancelled) return ECANCELED;
    }

    int cancellation;
    int error = pthread_setcancelstate(PTHREAD_CANCEL_DISABLE, &cancellation);
    if (error) return error;
    int expected = 0;
    if (!atomic_compare_exchange_strong(&pane_in_flight, &expected, 1)) {
        pthread_setcancelstate(cancellation, NULL);
        return EBUSY;
    }

    @autoreleasepool {
        pane_job *job = NULL;
        // The Full command dictionary registers both allowed names in MAIN.
        error = check(command);
        if (!error) error = create_pane_job(&job);
        if (!error) {
            job->compiler_lease = owner;
            job->compiler_previous_cwd = -1;
            job->start_registered = start;
            job->command = strdup(command);
            job->cols = 80;
            job->rows = 24;
            if (!job->command) error = ENOMEM;
        }
        if (!error) error = copy_compiler_vector(argv, &job->registered_argv);
        if (!error) error = copy_compiler_vector(envp, &job->env);
        if (!error) error = prepare_compiler_streams(job, streams, cwd);
        if (!error) {
            job->compiler_previous_cwd = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
            if (job->compiler_previous_cwd < 0) error = errno;
        }
        if (!error && owner) @synchronized (owner) {
            if (owner->_cancelled) error = ECANCELED;
            else owner->_registration = job->registration;
        }
        if (!error) {
            pthread_t thread;
            job->refs = 2;
            error = pthread_create(&thread, NULL, run_pane, job);
            if (!error) {
                // A fresh joinable thread owns the cwd until its cleanup completes.
                pthread_join(thread, NULL);
                error = job->completion_error;
                if (!error) *status = job->status;
                close(job->compiler_previous_cwd);
                drop_reference(job);
                pthread_setcancelstate(cancellation, NULL);
                return error;
            }
            job->refs = 1;
        }
        if (job) {
            if (job->compiler_previous_cwd >= 0) close(job->compiler_previous_cwd);
            close_streams(job);
            drop_reference(job);
        }
    }
    atomic_store(&pane_in_flight, 0);
    pthread_setcancelstate(cancellation, NULL);
    return error;
}
