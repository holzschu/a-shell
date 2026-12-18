#import <Foundation/Foundation.h>
#import "ios_system/ios_system.h"
#include "HostPane.h"

#include <err.h>
#include <fcntl.h>
#include <pthread.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// A failed assertion must terminate the disposable process even with runtime threads active.
#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "line %d: %s\n", __LINE__, #condition); \
        _Exit(1); \
    } \
} while (0)

static const char *const arguments[] = {
    "driver alias with spaces", "", "two words; $HOME", "a\"b'c\\d", "source file.c", NULL,
};
static const char *const blocking_arguments[] = {"blocking compiler", NULL};
static const char *const cwd_arguments[] = {"check compiler cwd", NULL};

__attribute__((used, visibility("default")))
int host_compiler_fixture(int argc, char **argv) {
    bool check_cwd = argc == 1 && strcmp(argv[0], cwd_arguments[0]) == 0;
    if (argc == 1 && (check_cwd || strcmp(argv[0], blocking_arguments[0]) == 0)) {
        char release;
        CHECK(write(fileno(thread_stdout), "R", 1) == 1);
        CHECK(read(fileno(thread_stdin), &release, 1) == 1 && release == 'G');
        pthread_testcancel();
        if (check_cwd) {
            FILE *source = fopen("source file.c", "r");
            char observed = source ? fgetc(source) : '?';
            if (source) CHECK(fclose(source) == 0);
            CHECK(write(fileno(thread_stdout), &observed, 1) == 1);
        }
        return 37;
    }
    CHECK(argc == 5 && argv[5] == NULL);
    for (int i = 0; i < argc; i++) CHECK(strcmp(argv[i], arguments[i]) == 0);
    CHECK(strcmp(ios_getenv("ASHELL_HOST_COMPILER_FIXTURE") ?: "", "override with spaces") == 0);

    FILE *source = fopen(argv[4], "r");
    CHECK(source && fgetc(source) == 'C' && fclose(source) == 0);
    CHECK(fgetc(thread_stdin) == 'I' && fgetc(thread_stdin) == EOF);

    int directory = open(".", O_RDONLY | O_DIRECTORY);
    CHECK(directory >= 0);
    int streams[] = {fileno(thread_stdin), fileno(thread_stdout), fileno(thread_stderr)};
    int status;
    CHECK(ashell_host_run_compiler("cc", arguments, NULL, streams, directory, &status) == EBUSY);
    CHECK(close(directory) == 0);

    // Restoration must follow the caller's held directory if its former name moves.
    if (access("../caller before", F_OK) == 0) CHECK(rename("../caller before", "../caller after") == 0);
    CHECK(fputs("stdout only\n", thread_stdout) >= 0);
    CHECK(fputs("stderr only\n", thread_stderr) >= 0);
    return 37;
}

static void check_output(int fd, const char *expected) {
    char contents[64];
    CHECK(pread(fd, contents, sizeof(contents), 0) == (ssize_t)strlen(expected));
    CHECK(memcmp(contents, expected, strlen(expected)) == 0);
}

static void check_concurrent_cd(int directory, int errors) {
    CHECK(mkdir("../other session", 0700) == 0);
    int other = open("../other session", O_RDONLY | O_DIRECTORY);
    CHECK(other >= 0);
    int source = openat(other, "source file.c", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(source >= 0 && write(source, "S", 1) == 1 && close(source) == 0);
    struct stat expected, observed;
    CHECK(fstat(other, &expected) == 0 && close(other) == 0);
    int caller = open(".", O_RDONLY | O_DIRECTORY);
    CHECK(caller >= 0);
    static const char session[] = "host-compiler-other-session";
    ios_switchSession(session);
    ios_setContext((void *)session);

    int input[2], output[2];
    CHECK(pipe(input) == 0 && pipe(output) == 0);
    int in = input[0], out = output[1];
    __block int result, status = -1;
    dispatch_group_t finished = dispatch_group_create();
    dispatch_group_async(finished, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        int command_streams[] = {in, out, errors};
        result = ashell_host_run_compiler("clang", cwd_arguments, NULL, command_streams, directory, &status);
    });
    char receipt;
    CHECK(read(output[0], &receipt, 1) == 1 && receipt == 'R');
    char *cd[] = {"cd", "../other session", NULL};
    CHECK(cd_main(2, cd) == 0);
    CHECK(stat(".", &observed) == 0 && observed.st_dev == expected.st_dev && observed.st_ino == expected.st_ino);
    CHECK(write(input[1], "G", 1) == 1);
    CHECK(dispatch_group_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
    CHECK(read(output[0], &receipt, 1) == 1 && receipt == 'S');
    CHECK(stat(".", &observed) == 0);
    CHECK(close(output[0]) == 0 && close(output[1]) == 0);
    CHECK(close(input[0]) == 0 && close(input[1]) == 0);
    ios_closeSession(session);
    CHECK(fchdir(caller) == 0 && close(caller) == 0);
    CHECK(observed.st_dev == expected.st_dev && observed.st_ino == expected.st_ino);
    CHECK(result == EBUSY && status == -1);
}

static void check_compiler_cancellation(int directory, int errors) {
    struct stat caller;
    CHECK(stat(".", &caller) == 0);
    AShellHostCompilerLease *previous = nil;
    for (int attempt = 0; attempt < 3; attempt++) {
        AShellHostCompilerLease *lease = [AShellHostCompilerLease new];
        dispatch_group_t finished = dispatch_group_create();
        int input[2], output[2];
        CHECK(pipe(input) == 0 && pipe(output) == 0);
        int in = input[0], out = output[1];
        __block int result, status = -1;
        dispatch_group_async(finished, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int streams[] = {in, out, errors};
            result = ashell_host_run_compiler_with_lease("clang", blocking_arguments, NULL, streams, directory, &status, lease);
        });
        char ready;
        CHECK(read(output[0], &ready, 1) == 1 && ready == 'R');
        int streams[] = {in, out, errors}, busy_status = -1;
        CHECK(ashell_host_run_compiler("cc", blocking_arguments, NULL, streams, directory, &busy_status) == EBUSY);
        // A late first cancellation after a normal exit must also be harmless.
        if (previous) {
            [previous cancel];
            CHECK(write(input[1], "G", 1) == 1);
        } else {
            [lease cancel];
        }
        CHECK(dispatch_group_wait(finished, dispatch_time(DISPATCH_TIME_NOW, 3 * NSEC_PER_SEC)) == 0);
        if (attempt == 0) CHECK(result == ECANCELED && status == -1);
        else CHECK(result == 0 && status == 37);
        struct stat restored;
        CHECK(stat(".", &restored) == 0 && restored.st_dev == caller.st_dev && restored.st_ino == caller.st_ino);
        CHECK(close(output[1]) == 0 && read(output[0], &ready, 1) == 0);
        CHECK(close(input[0]) == 0 && close(input[1]) == 0);
        CHECK(close(output[0]) == 0);
        previous = lease;
    }

    AShellHostCompilerLease *preCancelled = [AShellHostCompilerLease new];
    [preCancelled cancel];
    int null = open("/dev/null", O_RDWR);
    CHECK(null >= 0);
    int streams[] = {null, null, errors}, status = -1;
    CHECK(ashell_host_run_compiler_with_lease("cc", blocking_arguments, NULL, streams,
                                             directory, &status, preCancelled) == ECANCELED);
    CHECK(status == -1 && close(null) == 0);
}

int main(int argc, char **argv) {
    @autoreleasepool {
        alarm(20);
        CHECK(argc == 2 && chdir(argv[1]) == 0);
        CHECK(mkdir("caller before", 0700) == 0 && mkdir("directory before", 0700) == 0);
        int directory = open("directory before", O_RDONLY | O_DIRECTORY);
        CHECK(directory >= 0 && rename("directory before", "directory after") == 0);
        int source = openat(directory, "source file.c", O_WRONLY | O_CREAT | O_EXCL, 0600);
        CHECK(source >= 0 && write(source, "C", 1) == 1 && close(source) == 0);
        CHECK(chdir("caller before") == 0);
        struct stat caller;
        CHECK(stat(".", &caller) == 0);

        int output = open("stdout capture", O_RDWR | O_CREAT | O_EXCL, 0600);
        int errors = open("stderr capture", O_RDWR | O_CREAT | O_EXCL, 0600);
        CHECK(output >= 0 && errors >= 0);
        const char *const env[] = {"ASHELL_HOST_COMPILER_FIXTURE=override with spaces", NULL};
        const char *const commands[] = {"clang", "cc"};
        for (size_t i = 0; i < sizeof(commands) / sizeof(*commands); i++) {
            int input[2];
            CHECK(pipe(input) == 0 && write(input[1], "I", 1) == 1 && close(input[1]) == 0);
            int streams[] = {input[0], output, errors};
            int status = -1;
            CHECK(ashell_host_run_compiler("other", arguments, env, streams, directory, &status) == ENOTSUP);
            CHECK(ashell_host_run_compiler("./clang", arguments, env, streams, directory, &status) == ENOTSUP);
            int wrong_direction[] = {input[0], input[0], errors};
            CHECK(ashell_host_run_compiler(commands[i], arguments, env, wrong_direction, directory, &status) == EACCES);
            CHECK(ashell_host_run_compiler(commands[i], arguments, env, streams, output, &status) == ENOTDIR);
            int result = ashell_host_run_compiler(commands[i], arguments, env, streams, directory, &status);
            if (result) errc(1, result, "%s", commands[i]);
            CHECK(status == 37);
            CHECK(fcntl(input[0], F_GETFD) >= 0 && close(input[0]) == 0);
            CHECK(fcntl(directory, F_GETFD) >= 0);
            check_output(output, "stdout only\n");
            check_output(errors, "stderr only\n");
            CHECK(ftruncate(output, 0) == 0 && lseek(output, 0, SEEK_SET) == 0);
            CHECK(ftruncate(errors, 0) == 0 && lseek(errors, 0, SEEK_SET) == 0);

            struct stat restored;
            CHECK(stat(".", &restored) == 0);
            CHECK(restored.st_dev == caller.st_dev && restored.st_ino == caller.st_ino);
            CHECK(access("../caller after", F_OK) == 0);
            CHECK(!getenv("ASHELL_HOST_COMPILER_FIXTURE"));
        }
        check_compiler_cancellation(directory, errors);
        check_concurrent_cd(directory, errors);
        // A valid directory descriptor must still obey the session's directory policy.
        CHECK(ios_setMiniRoot(NSFileManager.defaultManager.currentDirectoryPath) == 1);
        int input[2];
        CHECK(pipe(input) == 0 && write(input[1], "I", 1) == 1 && close(input[1]) == 0);
        int streams[] = {input[0], output, errors};
        int status = -1;
        CHECK(ashell_host_run_compiler("cc", arguments, env, streams, directory, &status) == EACCES);
        CHECK(close(input[0]) == 0 && status == -1);
        struct stat restored;
        CHECK(stat(".", &restored) == 0);
        CHECK(restored.st_dev == caller.st_dev && restored.st_ino == caller.st_ino);
        CHECK(lseek(output, 0, SEEK_END) == 0 && lseek(errors, 0, SEEK_END) == 0);
        CHECK(close(output) == 0 && close(errors) == 0 && close(directory) == 0);
        puts("process-host-compiler-ok");
        return 0;
    }
}
