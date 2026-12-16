#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#ifndef __wasi__
#include <sys/resource.h>
#endif
#include <sys/stat.h>
#include <sys/wait.h>
#include <time.h>
#include <unistd.h>

#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "%s:%d: %s (errno=%d)\n", __func__, __LINE__, #condition, errno); \
        exit(1); \
    } \
} while (0)

#define SPAWN_CHECK(call) do { \
    int error = (call); \
    if (error != 0) { \
        fprintf(stderr, "%s:%d: %s returned %d\n", __func__, __LINE__, #call, error); \
        exit(1); \
    } \
} while (0)

static char *empty_env[] = { NULL };
static char *fixture_env[] = { "POSIX_FIXTURE=child", "POSIX_EMPTY=", "POSIX_EQUALS=one=two=",
                               NULL };

static void read_exact(int fd, const char *expected)
{
    while (*expected) {
        char c;
        ssize_t size = read(fd, &c, 1);
        if (size == -1 && errno == EINTR) continue;
        CHECK(size == 1 && c == *expected);
        ++expected;
    }
}

static void expect_end(int fd)
{
    char extra;
    ssize_t size;
    do {
        size = read(fd, &extra, 1);
    } while (size == -1 && errno == EINTR);
    CHECK(size == 0);
    CHECK(close(fd) == 0);
}

static int reap(pid_t pid)
{
    int status;
    pid_t result;
    do {
        result = waitpid(pid, &status, 0);
    } while (result == -1 && errno == EINTR);
    CHECK(pid > 0 && result == pid);
    CHECK(waitpid(pid, NULL, WNOHANG) == -1 && errno == ECHILD);
    return status;
}

static void expect_exit(pid_t pid, int code)
{
    int status = reap(pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == code);
}

/* Adapted from libc-test src/functional/spawn.c. See LIBC-TEST-LICENSE. */
static void native_pipe(void)
{
    int fds[2];
    pid_t pid;
    char *args[] = { "echo", "hello", NULL };
    posix_spawn_file_actions_t actions;
    CHECK(pipe(fds) == 0);
    SPAWN_CHECK(posix_spawn_file_actions_init(&actions));
    SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, fds[0]));
    SPAWN_CHECK(posix_spawn_file_actions_adddup2(&actions, fds[1], STDOUT_FILENO));
    SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, fds[1]));
    SPAWN_CHECK(posix_spawnp(&pid, "echo", &actions, NULL, args, empty_env));
    SPAWN_CHECK(posix_spawn_file_actions_destroy(&actions));
    CHECK(close(fds[1]) == 0);
    read_exact(fds[0], "hello\n");
    expect_end(fds[0]);
    expect_exit(pid, 0);
}

static void write_witness(const char *path)
{
    int fd = open(path, O_CREAT | O_EXCL | O_WRONLY, 0600);
    CHECK(fd >= 0 && write(fd, "cwd\n", 4) == 4 && close(fd) == 0);
}

static void init_spawn_mask(posix_spawnattr_t *attributes, int signo)
{
    sigset_t mask;
    CHECK(sigemptyset(&mask) == 0 && sigaddset(&mask, signo) == 0);
    SPAWN_CHECK(posix_spawnattr_init(attributes));
    SPAWN_CHECK(posix_spawnattr_setsigmask(attributes, &mask));
    SPAWN_CHECK(posix_spawnattr_setflags(attributes, POSIX_SPAWN_SETSIGMASK));
}

static void spawn_path(const char *image)
{
    CHECK(image[0] == '/');
    write_witness("witness");
    pid_t pid;
    char *args[] = { "fixture argv zero", "status-child", "", "two words; $HOME", NULL };
    CHECK(setenv("POSIX_PARENT_ONLY", "parent", 1) == 0);
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, fixture_env));
    expect_exit(pid, 37);

    char *directory = strdup(image);
    CHECK(directory);
    char *name = strrchr(directory, '/');
    *name++ = '\0';
    CHECK(setenv("PATH", directory, 1) == 0);
    SPAWN_CHECK(posix_spawnp(&pid, name, NULL, NULL, args, fixture_env));
    expect_exit(pid, 37);

    CHECK(mkdir("empty-path", 0700) == 0);
    size_t path_size = sizeof "empty-path:" + strlen(directory);
    char *path = malloc(path_size);
    CHECK(path);
    snprintf(path, path_size, "empty-path:%s", directory);
    CHECK(setenv("PATH", path, 1) == 0);
    posix_spawnattr_t attributes;
    init_spawn_mask(&attributes, SIGUSR1);
    char *masked_args[] = { "signal image", "mask-child", "usr1", NULL };
    SPAWN_CHECK(posix_spawnp(&pid, name, NULL, &attributes, masked_args, empty_env));
    SPAWN_CHECK(posix_spawnattr_destroy(&attributes));
    expect_exit(pid, 0);
    CHECK(rmdir("empty-path") == 0);
    free(path);
    free(directory);
    CHECK(strcmp(getenv("POSIX_PARENT_ONLY"), "parent") == 0);
    CHECK(unlink("witness") == 0);
}

static void read_witness(void)
{
    int fd = open("witness", O_RDONLY);
    CHECK(fd >= 0);
    read_exact(fd, "cwd\n");
    expect_end(fd);
}

static void fork_exec(const char *image)
{
    int fds[2];
    CHECK(mkdir("sub", 0700) == 0);
    write_witness("sub/witness");
    CHECK(pipe(fds) == 0);
    CHECK(setenv("POSIX_PARENT_ONLY", "parent", 1) == 0);
    pid_t pid = fork();
    CHECK(pid >= 0);
    if (pid == 0) {
        CHECK(close(fds[0]) == 0);
        CHECK(dup2(fds[1], STDOUT_FILENO) == STDOUT_FILENO && close(fds[1]) == 0);
        CHECK(chdir("sub") == 0);
        char *args[] = { "fixture argv zero", "cwd-child", "", "two words; $HOME", NULL };
        execve("./missing-image", args, fixture_env);
        CHECK(errno == ENOENT);
        CHECK(write(STDOUT_FILENO, "E", 1) == 1);
        execve(image, args, fixture_env);
        CHECK(0 && "execve returned");
    }
    CHECK(close(fds[1]) == 0);
    read_exact(fds[0], "ER\n");
    expect_end(fds[0]);
    expect_exit(pid, 37);
    CHECK(access("witness", F_OK) == -1 && errno == ENOENT);
    CHECK(unlink("sub/witness") == 0 && rmdir("sub") == 0);
}

static void errors(const char *image)
{
    pid_t pid;
    char *args[] = { "missing", NULL };
    CHECK(posix_spawn(&pid, "./missing-image", NULL, NULL, args, empty_env) == ENOENT);
    CHECK(posix_spawnp(&pid, "posix-suite-missing-command", NULL, NULL, args, empty_env) == ENOENT);
    CHECK(close(-1) == -1 && errno == EBADF);
    CHECK(open("./missing-file", O_RDONLY) == -1 && errno == ENOENT);
    CHECK(waitpid(-1, NULL, 0) == -1 && errno == ECHILD);

    CHECK(mkdir("empty-path", 0700) == 0);
    CHECK(setenv("PATH", "empty-path", 1) == 0);
    posix_spawnattr_t attributes;
    init_spawn_mask(&attributes, SIGTERM);
    int error = posix_spawnp(&pid, "posix-suite-missing-command", NULL, &attributes, args, empty_env);
    SPAWN_CHECK(posix_spawnattr_destroy(&attributes));
    CHECK(rmdir("empty-path") == 0);
    if (error != ENOENT) {
        fprintf(stderr, "masked posix_spawnp returned %d (%s), expected ENOENT\n", error, strerror(error));
        exit(1);
    }
    CHECK(waitpid(-1, NULL, 0) == -1 && errno == ECHILD);

    const char invalid[] = "not an executable\n";
    int fd = open("invalid-image.wasm", O_CREAT | O_EXCL | O_WRONLY, 0700);
    CHECK(fd >= 0);
    CHECK(write(fd, invalid, sizeof invalid - 1) == (ssize_t)(sizeof invalid - 1));
    CHECK(close(fd) == 0);
    error = posix_spawn(&pid, "./invalid-image.wasm", NULL, NULL, args, empty_env);
    if (error != ENOEXEC) {
        fprintf(stderr, "invalid image posix_spawn returned %d (%s), expected ENOEXEC\n",
                error, strerror(error));
        exit(1);
    }
    CHECK(waitpid(-1, NULL, 0) == -1 && errno == ECHILD);
    CHECK(unlink("invalid-image.wasm") == 0);
    char *valid_args[] = { "recovery image", "bench-child", NULL };
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, valid_args, empty_env));
    expect_exit(pid, 42);
}

static void descriptors(const char *image)
{
    CHECK(mkdir("sub", 0700) == 0 && chdir("sub") == 0);
    int fd = open("data", O_CREAT | O_EXCL | O_RDWR, 0600);
    CHECK(fd >= 0);
    int source = fcntl(fd, F_DUPFD, 10);
    CHECK(source >= 10 && close(fd) == 0);
    for (int target = 3; target <= 9; ++target)
        CHECK(dup2(source, target) == target);
    CHECK(close(source) == 0);
    CHECK(write(3, "abcdefg", 7) == 7 && lseek(4, 0, SEEK_SET) == 0);
    read_exact(5, "a");
    CHECK(fcntl(9, F_SETFD, FD_CLOEXEC) == 0);
    CHECK(fcntl(9, F_GETFD) == FD_CLOEXEC);

    CHECK(chdir("..") == 0);
    int dir = open("sub", O_RDONLY);
    CHECK(dir >= 0);
    fd = openat(dir, "data", O_RDONLY);
    CHECK(fd >= 0);
    read_exact(fd, "abcdefg");
    expect_end(fd);
    CHECK(close(dir) == 0);

    pid_t pid;
    char *args[] = { "fd image", "fd-child", NULL };
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
    expect_exit(pid, 41);
    read_exact(4, "c");
    for (int target = 3; target <= 9; ++target)
        CHECK(close(target) == 0);
    CHECK(unlink("sub/data") == 0 && rmdir("sub") == 0);
}

enum { identity_size = 96 };

static void read_identity(char identity[identity_size])
{
    uid_t uid = getuid(), euid = geteuid();
    gid_t gid = getgid(), egid = getegid();
    CHECK(uid != (uid_t)-1 && euid != (uid_t)-1);
    CHECK(gid != (gid_t)-1 && egid != (gid_t)-1);
    int length = snprintf(identity, identity_size, "%ju:%ju:%ju:%ju",
                          (uintmax_t)uid, (uintmax_t)euid, (uintmax_t)gid, (uintmax_t)egid);
    CHECK(length > 0 && length < identity_size);
}

static void check_owner(int fd, const char *path, mode_t mode)
{
    struct stat by_path, by_fd, dir;
    CHECK(stat(".", &dir) == 0);
    CHECK(stat(path, &by_path) == 0 && fstat(fd, &by_fd) == 0);
    CHECK(by_path.st_uid == by_fd.st_uid && by_fd.st_uid == geteuid());
    /* A new file may take its group from the containing directory. */
    CHECK(by_path.st_gid == by_fd.st_gid);
    CHECK(by_fd.st_gid == getegid() || by_fd.st_gid == dir.st_gid);
    CHECK((by_path.st_mode & 0777) == mode && (by_fd.st_mode & 0777) == mode);
}

static void modes(const char *image)
{
    struct stat info;
    mode_t previous = umask(027);
    CHECK(previous != (mode_t)-1 && umask(027) == 027);
    int fd = open("mode", O_CREAT | O_EXCL | O_RDWR, 0666);
    CHECK(fd >= 0);
    check_owner(fd, "mode", 0640);
    CHECK(fchmod(fd, 0604) == 0 && stat("mode", &info) == 0 && (info.st_mode & 0777) == 0604);
    CHECK(chmod("mode", 0740) == 0 && fstat(fd, &info) == 0 && (info.st_mode & 0777) == 0740);
    CHECK(lstat("mode", &info) == 0 && S_ISREG(info.st_mode));
    CHECK(fstatat(AT_FDCWD, "mode", &info, 0) == 0 && (info.st_mode & 0777) == 0740);
    CHECK(close(fd) == 0 && unlink("mode") == 0);

    char identity[identity_size];
    read_identity(identity);
    pid_t pid;
    char *args[] = { "modes image", "modes-child", identity, NULL };
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
    expect_exit(pid, 43);
    CHECK(stat("child-mode", &info) == 0 && (info.st_mode & 0777) == 0640);
    CHECK(unlink("child-mode") == 0);
    CHECK(umask(previous) == 027);
}

static void spawn_dispositions(const char *image)
{
    pid_t pid;
    char *args[] = { "signal image", "disposition-child", "ignored", NULL };
    CHECK(signal(SIGTERM, SIG_IGN) != SIG_ERR);
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
    expect_exit(pid, 0);
    CHECK(signal(SIGTERM, SIG_DFL) != SIG_ERR);
    args[2] = "default";
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
    expect_exit(pid, 0);
}

static void spawn_masks(const char *image)
{
    sigset_t term, original;
    CHECK(sigemptyset(&term) == 0 && sigaddset(&term, SIGTERM) == 0);
    CHECK(sigprocmask(SIG_SETMASK, &term, &original) == 0);
    pid_t pid;
    char *args[] = { "signal image", "mask-child", "term", NULL };
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
    expect_exit(pid, 0);

    posix_spawnattr_t attributes;
    init_spawn_mask(&attributes, SIGUSR1);
    args[2] = "usr1";
    SPAWN_CHECK(posix_spawn(&pid, image, NULL, &attributes, args, empty_env));
    SPAWN_CHECK(posix_spawnattr_destroy(&attributes));
    expect_exit(pid, 0);
    CHECK(sigprocmask(SIG_SETMASK, &original, NULL) == 0);
}

static void signal_child(const char *image)
{
    spawn_dispositions(image);
    spawn_masks(image);

    int in[2], out[2], status;
    pid_t pid;
    posix_spawn_file_actions_t actions;
    posix_spawnattr_t attributes;
    sigset_t defaults;
    CHECK(pipe(in) == 0 && pipe(out) == 0);
    SPAWN_CHECK(posix_spawn_file_actions_init(&actions));
    SPAWN_CHECK(posix_spawn_file_actions_adddup2(&actions, in[0], STDIN_FILENO));
    SPAWN_CHECK(posix_spawn_file_actions_adddup2(&actions, out[1], STDOUT_FILENO));
    for (int i = 0; i < 2; ++i) {
        SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, in[i]));
        SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, out[i]));
    }
    SPAWN_CHECK(posix_spawnattr_init(&attributes));
    CHECK(sigemptyset(&defaults) == 0 && sigaddset(&defaults, SIGTERM) == 0);
    CHECK(signal(SIGTERM, SIG_IGN) != SIG_ERR);
    SPAWN_CHECK(posix_spawnattr_setsigdefault(&attributes, &defaults));
    SPAWN_CHECK(posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGDEF));
    char *args[] = { "signal image", "block-child", NULL };
    SPAWN_CHECK(posix_spawn(&pid, image, &actions, &attributes, args, empty_env));
    CHECK(signal(SIGTERM, SIG_DFL) != SIG_ERR);
    SPAWN_CHECK(posix_spawnattr_destroy(&attributes));
    SPAWN_CHECK(posix_spawn_file_actions_destroy(&actions));
    CHECK(close(in[0]) == 0 && close(out[1]) == 0);
    read_exact(out[0], "ready\n");
    CHECK(waitpid(pid, &status, WNOHANG) == 0);
    CHECK(kill(pid, 0) == 0 && kill(pid, SIGTERM) == 0);
    status = reap(pid);
    CHECK(WIFSIGNALED(status) && WTERMSIG(status) == SIGTERM);
    expect_end(out[0]);
    CHECK(close(in[1]) == 0);
}

static void benchmark(const char *image, int use_fork)
{
    enum { launches = 100, parent_bytes = 8 * 1024 * 1024 };
    int slot = dup(STDOUT_FILENO);
    CHECK(slot >= 0 && close(slot) == 0);
    char *memory = malloc(parent_bytes);
    CHECK(memory);
    volatile char *pages = memory;
    for (size_t i = 0; i < parent_bytes; i += 4096) pages[i] = 1;

    char *args[] = { "bench image", "bench-child", NULL };
    struct timespec start, end;
    CHECK(clock_gettime(CLOCK_MONOTONIC, &start) == 0);
    for (int i = 0; i < launches; ++i) {
        pid_t pid;
        if (use_fork) {
            pid = fork();
            CHECK(pid >= 0);
            if (pid == 0) {
                execve(image, args, empty_env);
                CHECK(0 && "benchmark execve returned");
            }
        } else {
            SPAWN_CHECK(posix_spawn(&pid, image, NULL, NULL, args, empty_env));
        }
        expect_exit(pid, 42);
    }
    CHECK(clock_gettime(CLOCK_MONOTONIC, &end) == 0);
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
    CHECK(dup(STDOUT_FILENO) == slot && close(slot) == 0);
    free(memory);
    double seconds = difftime(end.tv_sec, start.tv_sec) + (end.tv_nsec - start.tv_nsec) / 1e9;
    CHECK(seconds > 0);
    printf("bench method=%s launches=%d parent_bytes=%d seconds=%.6f",
           use_fork ? "fork-exec" : "spawn", launches, parent_bytes, seconds);
#ifdef __wasi__
    puts(" peak_rss=unavailable");
#else
    struct rusage parent, children;
    CHECK(getrusage(RUSAGE_SELF, &parent) == 0 && parent.ru_maxrss > 0);
    CHECK(getrusage(RUSAGE_CHILDREN, &children) == 0 && children.ru_maxrss > 0);
#ifdef __APPLE__
    const char *unit = "bytes";
#else
    const char *unit = "KiB";
#endif
    printf(" parent_peak_rss=%ld child_peak_rss=%ld rss_unit=%s\n",
           parent.ru_maxrss, children.ru_maxrss, unit);
#endif
}

/* Run separately on a disposable app with no occupied panes. */
static void worker_limit(const char *image)
{
    pid_t children[11], next;
    int barrier[2], error = 0, count = 0;
    char *hold[] = { "pool", "hold-child", NULL };
    char *retry[] = { "pool", "bench-child", NULL };
    posix_spawn_file_actions_t actions;
    int slot = dup(STDOUT_FILENO);
    CHECK(slot >= 0 && close(slot) == 0);
    CHECK(pipe(barrier) == 0);
    SPAWN_CHECK(posix_spawn_file_actions_init(&actions));
    SPAWN_CHECK(posix_spawn_file_actions_adddup2(&actions, barrier[0], STDIN_FILENO));
    SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, barrier[0]));
    SPAWN_CHECK(posix_spawn_file_actions_addclose(&actions, barrier[1]));
    while (count < 11) {
        error = posix_spawn(&children[count], image, &actions, NULL, hold, empty_env);
        if (error) break;
        ++count;
    }
    SPAWN_CHECK(posix_spawn_file_actions_destroy(&actions));
    CHECK(close(barrier[0]) == 0 && close(barrier[1]) == 0);
    for (int i = 0; i < count; ++i) expect_exit(children[i], 42);
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
    CHECK(dup(STDOUT_FILENO) == slot && close(slot) == 0);
    SPAWN_CHECK(posix_spawn(&next, image, NULL, NULL, retry, empty_env));
    expect_exit(next, 42);
    printf("workers=%d error=%d recovered=42\n", count, error);
    CHECK(count > 0 && count <= 10 && error == EAGAIN);
}

int main(int argc, char **argv)
{
    CHECK(argc >= 2);
    const char *mode = argv[1];
    if (strcmp(mode, "runtime-exit") == 0) {
        puts("ok runtime-exit");
        return 23;
    }
    if (strcmp(mode, "bench-child") == 0) return 42;
    if (strcmp(mode, "hold-child") == 0) {
        char c;
        CHECK(read(STDIN_FILENO, &c, 1) == 0);
        return 42;
    }
    if (strcmp(mode, "modes-child") == 0) {
        char identity[identity_size];
        read_identity(identity);
        CHECK(argc == 3 && strcmp(argv[2], identity) == 0);
        int fd = open("child-mode", O_CREAT | O_EXCL | O_RDWR, 0666);
        CHECK(fd >= 0);
        check_owner(fd, "child-mode", 0640);
        CHECK(close(fd) == 0);
        CHECK(umask(077) == 027);
        return 43;
    }
    if (strcmp(mode, "fd-child") == 0) {
        for (int fd = 3; fd <= 8; ++fd) CHECK(fcntl(fd, F_GETFD) >= 0);
        CHECK(fcntl(9, F_GETFD) == -1 && errno == EBADF);
        read_exact(8, "b");
        return 41;
    }
    if (strcmp(mode, "disposition-child") == 0) {
        struct sigaction action;
        CHECK(argc == 3 && sigaction(SIGTERM, NULL, &action) == 0);
        if (strcmp(argv[2], "ignored") == 0) {
            CHECK(action.sa_handler == SIG_IGN);
        } else {
            CHECK(strcmp(argv[2], "default") == 0 && action.sa_handler == SIG_DFL);
        }
        return 0;
    }
    if (strcmp(mode, "mask-child") == 0) {
        sigset_t mask;
        CHECK(argc == 3 && sigprocmask(SIG_SETMASK, NULL, &mask) == 0);
        if (strcmp(argv[2], "term") == 0) {
            CHECK(sigismember(&mask, SIGTERM) == 1 && sigismember(&mask, SIGUSR1) == 0);
        } else {
            CHECK(strcmp(argv[2], "usr1") == 0);
            CHECK(sigismember(&mask, SIGTERM) == 0 && sigismember(&mask, SIGUSR1) == 1);
        }
        return 0;
    }
    if (strcmp(mode, "block-child") == 0) {
        CHECK(write(STDOUT_FILENO, "ready\n", 6) == 6);
        read_exact(STDIN_FILENO, "X");
        return 99;
    }
    if (strcmp(mode, "status-child") == 0 || strcmp(mode, "cwd-child") == 0) {
        CHECK(argc == 4 && strcmp(argv[0], "fixture argv zero") == 0);
        CHECK(strcmp(argv[2], "") == 0 && strcmp(argv[3], "two words; $HOME") == 0);
        const char *env = getenv("POSIX_FIXTURE");
        CHECK(env && strcmp(env, "child") == 0 && !getenv("POSIX_PARENT_ONLY"));
        const char *empty = getenv("POSIX_EMPTY");
        const char *equals = getenv("POSIX_EQUALS");
        CHECK(empty && *empty == '\0');
        CHECK(equals && strcmp(equals, "one=two=") == 0);
        read_witness();
        if (strcmp(mode, "cwd-child") == 0) {
            char cwd[4096];
            CHECK(getcwd(cwd, sizeof cwd) && cwd[0] == '/');
            CHECK(strcmp(strrchr(cwd, '/'), "/sub") == 0);
            CHECK(write(STDOUT_FILENO, "R\n", 2) == 2);
        }
        return 37;
    }

    CHECK(argc == 3);
    const char *image = argv[2];
    if (strcmp(mode, "native-pipe") == 0) native_pipe();
    else if (strcmp(mode, "spawn-path") == 0) spawn_path(image);
    else if (strcmp(mode, "fork-exec") == 0) fork_exec(image);
    else if (strcmp(mode, "errors") == 0) errors(image);
    else if (strcmp(mode, "descriptors") == 0) descriptors(image);
    else if (strcmp(mode, "modes") == 0) modes(image);
    else if (strcmp(mode, "signal") == 0) signal_child(image);
    else if (strcmp(mode, "worker-limit") == 0) worker_limit(image);
    else if (strcmp(mode, "bench-spawn") == 0) benchmark(image, 0);
    else if (strcmp(mode, "bench-fork") == 0) benchmark(image, 1);
    else CHECK(0 && "unknown case");
    printf("ok %s\n", mode);
    return 0;
}
