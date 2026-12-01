// SPDX-License-Identifier: 0BSD
#import "ios_system/ios_system.h"
#include "NativePane.h"
#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <poll.h>
#include <stdio.h>
#include <unistd.h>

// Only unused UIKit UI is substituted; commands run through the real pane and ios_system.
#if TARGET_OS_OSX
@implementation UIPasteboard
+ (instancetype)generalPasteboard { return nil; }
@dynamic hasStrings, hasURLs, string, URL;
@end
#endif
void display_alert(NSString *title, NSString *message) { (void)title; (void)message; abort(); }

__attribute__((visibility("default"), used)) int parked_start_fixture(int argc, char **argv) {
    if (argc != 2) return 64;
    int marker = open(argv[1], O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (marker < 0) return 65;
    if (close(marker)) return 66;
    if (fputs("guest-ran\n", thread_stdout) < 0 || fflush(thread_stdout)) return 67;
    return 3;
}

static int wait_for_completion(void *job, int *status) {
    for (int tries = 0; tries < 500; ++tries) {
        int result = ashell_pane_poll(job, status);
        if (result) return result;
        usleep(10000);
    }
    return -ETIMEDOUT;
}

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 2) return 70;
        char original[PATH_MAX], restored[PATH_MAX];
        if (!getcwd(original, sizeof(original)) || !strcmp(original, argv[1])) return 85;
        initializeEnvironment();
        joinMainThread = false;
        const char *env[] = {"ASHELL_IOS_PTY=0", NULL};
        ashell_pane_options options = {.size = sizeof(options)};
        int fd = -1, status = -1;
        void *job = NULL;
        if (ashell_worker_pane_prepare("parked-start-fixture abort", argv[1], 80, 24, env, &options, &fd, &job)) return 71;
        struct pollfd output = {.fd = fd, .events = POLLIN};
        if (poll(&output, 1, 100) || ashell_pane_poll(job, &status) || status != -1) return 72;
        int other_fd = -1;
        void *other = NULL;
        if (ashell_pane_spawn_ex("parked-start-fixture refused", argv[1], 80, 24, env, &options,
                                &other_fd, &other) != EBUSY || other_fd != -1 || other) return 81;
        if (ashell_pane_cancel(job) || ashell_pane_cancel(job) || ashell_worker_pane_commit(job) != ECANCELED ||
            wait_for_completion(job, &status) != -ECANCELED) return 73;
        char discarded;
        if (poll(&output, 1, 5000) <= 0 || read(fd, &discarded, 1) != 0) return 88;
        ashell_pane_release(job);
        close(fd);
        char marker[PATH_MAX];
        int len = snprintf(marker, sizeof(marker), "%s/abort", argv[1]);
        if (len < 0 || (size_t)len >= sizeof(marker) || access(marker, F_OK) == 0 || errno != ENOENT) return 74;
        if (!getcwd(restored, sizeof(restored)) || strcmp(restored, original)) return 86;
        if (ashell_worker_pane_prepare("parked-start-fixture commit", argv[1], 80, 24, env, &options, &fd, &job)) return 75;
        output.fd = fd;
        output.revents = 0;
        if (poll(&output, 1, 100) || ashell_worker_pane_commit(job) || ashell_worker_pane_commit(job)) return 76;
        if (wait_for_completion(job, &status) != 1 || status != 3 || ashell_worker_pane_commit(job)) return 77;
        char bytes[sizeof("guest-ran\n")] = {0};
        size_t used = 0;
        while (used < sizeof(bytes)) {
            ssize_t count = read(fd, bytes + used, sizeof(bytes) - used);
            if (count < 0 && errno == EINTR) continue;
            if (count < 0) return 78;
            if (!count) break;
            used += (size_t)count;
        }
        if (used != sizeof(bytes) - 1 || memcmp(bytes, "guest-ran\n", used)) return 78;
        if (!getcwd(restored, sizeof(restored)) || strcmp(restored, original)) return 87;
        ashell_pane_release(job);
        close(fd);
        if (ashell_pane_spawn_ex("parked-start-fixture immediate", argv[1], 80, 24, env, &options, &fd, &job)) return 79;
        if (ashell_worker_pane_commit(job) != EINVAL || wait_for_completion(job, &status) != 1 || status != 3) return 80;
        ashell_pane_release(job);
        close(fd);
        if (ashell_worker_pane_prepare("parked-start-fixture released", argv[1], 80, 24, env, &options, &fd, &job)) return 82;
        ashell_pane_release(job);
        output.fd = fd;
        output.revents = 0;
        if (poll(&output, 1, 5000) <= 0 || read(fd, bytes, 1) != 0) return 83;
        close(fd);
        len = snprintf(marker, sizeof(marker), "%s/released", argv[1]);
        if (len < 0 || (size_t)len >= sizeof(marker) || access(marker, F_OK) == 0 || errno != ENOENT) return 84;
        return puts("process-parked-start-ok") < 0;
    }
}
