#import <Foundation/Foundation.h>
#import <ios_system/ios_system.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>
#include "../ShellWorkers/NativePane.h"

// Run in a disposable process like pane-descriptors.m. No app container needed.
int main(void) {
    @autoreleasepool {
        thread_stdin = stdin;
        thread_stdout = stdout;
        thread_stderr = stderr;
        char path[PATH_MAX];
        snprintf(path, sizeof(path), "%s/pane-cwd.XXXXXX", NSTemporaryDirectory().fileSystemRepresentation);
        if (!mkdtemp(path)) return 1;
        alarm(10);
        int result = 1;
        for (int searchable = 0; searchable <= 1; searchable++) {
            if (chmod(path, searchable ? 0100 : 0400)) break;
            ashell_pane_options options = { .size = sizeof(options) };
            int output = -1;
            void *job = NULL;
            int error = ashell_worker_pane_prepare("true", path, 80, 24, NULL, &options, &output, &job);
            printf("searchable=%d prepare=%d\n", searchable, error);
            if (!error) {
                close(output);
                int cancelled = ashell_pane_cancel(job);
                int status, done;
                while (!(done = ashell_pane_poll(job, &status))) usleep(1000);
                ashell_pane_release(job);
                if (searchable && !cancelled && done == -ECANCELED) result = 0;
                break;
            }
            if (error != EACCES || job || output != -1) break;
        }
        if (rmdir(path)) return 1;
        return result;
    }
}
