#define _POSIX_C_SOURCE 200809L

#include <errno.h>
#include <fcntl.h>
#include <signal.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char **environ;

#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "line %d: %s (errno %d)\n", __LINE__, #condition, errno); \
        exit(1); \
    } \
} while (0)

static void expect_bytes(int fd, const char *expected) {
    char buffer[32];
    size_t count = strlen(expected);
    CHECK(count < sizeof(buffer));
    for (size_t offset = 0; offset < count;) {
        ssize_t got = read(fd, buffer + offset, count - offset);
        CHECK(got > 0);
        offset += (size_t)got;
    }
    CHECK(memcmp(buffer, expected, count) == 0);
    CHECK(read(fd, buffer, 1) == 0);
}

static void check_directory(int fd) {
    int descendant = openat(fd, "sub/leaf", O_RDONLY);
    CHECK(descendant >= 0);
    expect_bytes(descendant, "inside");
    CHECK(close(descendant) == 0);

    int outside = openat(fd, "../marker", O_RDONLY);
#ifdef __wasi__
    CHECK(outside == -1 && errno == EPERM);
#else
    CHECK(outside >= 0);
    expect_bytes(outside, "cwd");
    CHECK(close(outside) == 0);
#endif
}

static void check_sync_write(int fd, char byte) {
    int flags = fcntl(fd, F_GETFL);
    CHECK(flags >= 0);
    if ((flags & O_SYNC) != O_SYNC) {
        fprintf(stderr, "fd %d: F_GETFL returned %#x, expected O_SYNC (%#x)\n", fd, flags, O_SYNC);
        exit(1);
    }
    CHECK(lseek(fd, 0, SEEK_END) >= 0);
    CHECK(write(fd, &byte, 1) == 1);
    CHECK(close(fd) == 0);
}

static int child(void) {
    expect_bytes(STDIN_FILENO, "");
    CHECK(fcntl(12, F_GETFD) == -1 && errno == EBADF);
    CHECK(fcntl(14, F_GETFD) == -1 && errno == EBADF);
    CHECK(fcntl(13, F_GETFD) == 0);
    CHECK(write(13, "child", 5) == 5);
    int marker = open("marker", O_RDONLY);
    CHECK(marker >= 0);
    expect_bytes(marker, "cwd");
    CHECK(close(marker) == 0);
    check_directory(15);
    check_sync_write(16, 's');
    return 23;
}

static void wait_for(pid_t pid, int expected) {
    int status;
    CHECK(pid > 0 && waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == expected);
}

#ifdef __wasi__
static int check_image_admission(const char *path) {
    char *shell[] = {"sh", NULL};
    CHECK(setenv("PATH", path, 1) == 0);
    pid_t pid = -1;
    int error = posix_spawnp(&pid, shell[0], NULL, NULL, shell, environ);
    if (error != ENOENT) errno = error;
    CHECK(error == ENOENT && pid == -1);
    puts("spawn-image-admission-ok");
    return 0;
}

// Samurai redirects stdin before starting /bin/sh, including from the main app.
static int check_shell_stdin(char *self) {
    char *shell[] = {"sh", "-c", "if read line; then exit 91; fi; exit 23", NULL};
    posix_spawn_file_actions_t actions;
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0);
    pid_t pid = -1;
    int error = posix_spawn(&pid, "/bin/sh", &actions, NULL, shell, environ);
    if (error) errno = error;
    CHECK(error == 0);
    wait_for(pid, 23);

    // A shell read also fails on a closed descriptor. Check for actual EOF.
    char *guest[] = {self, "stdin-child", NULL};
    CHECK(posix_spawn(&pid, self, &actions, NULL, guest, environ) == 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    wait_for(pid, 0);
    expect_bytes(STDIN_FILENO, "parent stdin\n");
    puts("spawn-shell-stdin-ok");
    return 0;
}

static int check_stock_errors(void) {
    char *shell[] = {"sh", NULL};
    char *unknown[] = {"ashell-missing-spawn-probe", NULL};
    CHECK(mkdir("spawn-denied", 0700) == 0);
    int fd = open("spawn-denied/sh", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(fd >= 0 && close(fd) == 0);
    CHECK(setenv("PATH", "spawn-denied:spawn-missing", 1) == 0);

    pid_t pid = -1;
    CHECK(posix_spawn(&pid, "spawn-denied/sh", NULL, NULL, shell, environ) == EACCES && pid == -1);
    posix_spawn_file_actions_t actions;
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "missing/file", O_RDONLY, 0) == 0);
    int error = posix_spawnp(&pid, shell[0], &actions, NULL, shell, environ);
    if (error != ENOENT) errno = error;
    CHECK(error == ENOENT && pid == -1);
    CHECK(posix_spawnp(&pid, unknown[0], &actions, NULL, unknown, environ) == ENOENT && pid == -1);
    CHECK(rename("spawn-denied/sh", "spawn-denied/ashell-missing-spawn-probe") == 0);
    CHECK(posix_spawnp(&pid, unknown[0], &actions, NULL, unknown, environ) == EACCES && pid == -1);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    // A bundled PATH candidate must stop the search after a failed redirect,
    // even when a second lookup would find the same command.
    const char *app = getenv("APPDIR");
    CHECK(app && app[0] == '/');
    char path[4096];
    int length = snprintf(path, sizeof(path), "%s/bin:%s/bin", app, app);
    CHECK(length > 0 && (size_t)length < sizeof(path));
    CHECK(setenv("PATH", path, 1) == 0);
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "stock-created-once",
        O_WRONLY | O_CREAT | O_EXCL, 0600) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "missing/file", O_RDONLY, 0) == 0);
    CHECK(posix_spawnp(&pid, shell[0], &actions, NULL, shell, environ) == ENOENT && pid == -1);
    CHECK(access("stock-created-once", F_OK) == 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);

    // A native shell cannot inherit a mask changed inside the guest.
    sigset_t mask;
    CHECK(sigemptyset(&mask) == 0 && sigaddset(&mask, SIGTERM) == 0);
    CHECK(sigprocmask(SIG_BLOCK, &mask, NULL) == 0);
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "untouched",
        O_WRONLY | O_CREAT | O_EXCL, 0600) == 0);
    char *command[] = {"sh", "-c", "exit 0", NULL};
    error = posix_spawn(&pid, "/bin/sh", &actions, NULL, command, environ);
    if (!error) wait_for(pid, 0);
    CHECK(error == ENOTSUP && pid == -1);
    CHECK(access("untouched", F_OK) == -1 && errno == ENOENT);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    puts("spawn-stock-errors-ok");
    return 0;
}

static int check_shell_image(void) {
    char *shell[] = {"sh", "shell-child", NULL};
    posix_spawn_file_actions_t actions;
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "shell-output",
        O_WRONLY | O_CREAT | O_TRUNC, 0600) == 0);
    pid_t pid = -1;
    CHECK(posix_spawn(&pid, "/bin/sh", &actions, NULL, shell, environ) == 0);
    wait_for(pid, 37);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    int output = open("shell-output", O_RDONLY);
    CHECK(output >= 0);
    expect_bytes(output, "image shell");
    CHECK(close(output) == 0);

    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "shell-created-once",
        O_WRONLY | O_CREAT | O_EXCL, 0600) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "missing/file", O_RDONLY, 0) == 0);
    pid = -1;
    CHECK(posix_spawn(&pid, "/bin/sh", &actions, NULL, shell, environ) == ENOENT && pid == -1);
    CHECK(access("shell-created-once", F_OK) == 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    puts("spawn-shell-image-ok");
    return 0;
}
#endif

int main(int argc, char **argv) {
#ifdef __wasi__
    if (argc == 2 && strcmp(argv[1], "shell-child") == 0) {
        CHECK(write(STDOUT_FILENO, "image shell", 11) == 11);
        return 37;
    }
    if (argc == 2 && strcmp(argv[1], "--image-shell") == 0) return check_shell_image();
    if (argc == 2 && strcmp(argv[1], "stdin-child") == 0) {
        expect_bytes(STDIN_FILENO, "");
        return 0;
    }
    if (argc == 2 && strcmp(argv[1], "--shell-stdin") == 0) return check_shell_stdin(argv[0]);
    if (argc == 2 && strcmp(argv[1], "--stock-errors") == 0) return check_stock_errors();
    if (argc == 3 && strcmp(argv[1], "--image-admission") == 0) return check_image_admission(argv[2]);
#endif
    if (argc == 2 && strcmp(argv[1], "child") == 0) return child();
    CHECK(argc == 1);
    int marker = open("marker", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(marker >= 0 && write(marker, "cwd", 3) == 3 && close(marker) == 0);
    CHECK(mkdir("directory", 0700) == 0);
    CHECK(mkdir("directory/sub", 0700) == 0);
    int leaf = open("directory/sub/leaf", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(leaf >= 0 && write(leaf, "inside", 6) == 6 && close(leaf) == 0);
    int sync_file = open("sync-file", O_WRONLY | O_CREAT | O_EXCL, 0600);
    CHECK(sync_file >= 0 && write(sync_file, "base", 4) == 4 && close(sync_file) == 0);
    int parent = open("parent", O_RDWR | O_CREAT | O_EXCL, 0600);
    CHECK(parent >= 0 && dup2(parent, 12) == 12 && dup2(parent, 14) == 14);
    if (parent != 12 && parent != 14) CHECK(close(parent) == 0);
    CHECK(fcntl(14, F_SETFD, FD_CLOEXEC) == 0);
    mode_t mask = umask(0027);
    posix_spawn_file_actions_t actions;
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, -1, "unused", O_RDONLY, 0) == EBADF);
    char path[] = "result";
    CHECK(posix_spawn_file_actions_addopen(&actions, 12, path, O_WRONLY | O_CREAT | O_TRUNC, 0666) == 0);
    path[0] = 'X';
    CHECK(posix_spawn_file_actions_adddup2(&actions, 12, 13) == 0);
    CHECK(posix_spawn_file_actions_addclose(&actions, 12) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "/dev/null", O_RDONLY, 0) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, 15, "directory", O_RDONLY | O_DIRECTORY, 0) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, 16, "sync-file", O_WRONLY | O_SYNC, 0) == 0);
    CHECK(access("result", F_OK) == -1 && errno == ENOENT);
    char *args[] = {argv[0], "child", NULL};
    pid_t pid = -1;
    int error = posix_spawn(&pid, argv[0], &actions, NULL, args, environ);
    if (error) errno = error;
    CHECK(error == 0);
    wait_for(pid, 23);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    sync_file = open("sync-file", O_WRONLY | O_SYNC);
    CHECK(sync_file >= 0);
    check_sync_write(sync_file, 'o');
    sync_file = open("sync-file", O_RDONLY);
    CHECK(sync_file >= 0);
    expect_bytes(sync_file, "baseso");
    CHECK(close(sync_file) == 0);
    struct stat properties;
    CHECK(stat("result", &properties) == 0 && (properties.st_mode & 0777) == 0640);
    CHECK(access(path, F_OK) == -1 && errno == ENOENT);
    int result = open("result", O_RDONLY);
    CHECK(result >= 0);
    expect_bytes(result, "child");
    CHECK(close(result) == 0);
    CHECK(write(12, "parent", 6) == 6);
    CHECK(lseek(14, 0, SEEK_SET) == 0);
    expect_bytes(14, "parent");
    CHECK(fcntl(14, F_GETFD) == FD_CLOEXEC);
    CHECK(fcntl(13, F_GETFD) == -1 && errno == EBADF);
    expect_bytes(STDIN_FILENO, "parent stdin\n");

    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "missing/file", O_WRONLY | O_CREAT, 0600) == 0);
    pid = -1;
    CHECK(posix_spawn(&pid, argv[0], &actions, NULL, args, environ) == ENOENT && pid == -1);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);

    CHECK(posix_spawn_file_actions_init(&actions) == 0);
#ifdef __wasi__
    // Searching a second PATH entry would try the exclusive creation again.
    const char *name = strrchr(argv[0], '/');
    CHECK(setenv("PATH", ".:.", 1) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, 12, "created-once", O_WRONLY | O_CREAT | O_EXCL, 0600) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, 13, "missing/file", O_RDONLY, 0) == 0);
    CHECK(posix_spawnp(&pid, name ? name + 1 : argv[0], &actions, NULL, args, environ) == ENOENT && pid == -1);
    CHECK(access("created-once", F_OK) == 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);

    CHECK(symlink("/dev/null", "absolute-link") == 0);
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, "absolute-link", O_RDONLY, 0) == 0);
    CHECK(posix_spawn(&pid, argv[0], &actions, NULL, args, environ) == EPERM && pid == -1);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "result", O_WRONLY | O_TRUNC, 0) == 0);
    char *unknown[] = {"ashell-missing-spawn-probe", NULL};
    pid = -1;
    CHECK(posix_spawnp(&pid, unknown[0], &actions, NULL, unknown, environ) == ENOENT && pid == -1);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    result = open("result", O_RDONLY);
    CHECK(result >= 0);
    expect_bytes(result, "child");
    CHECK(close(result) == 0);
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
#endif
    CHECK(posix_spawn_file_actions_addopen(&actions, STDOUT_FILENO, "result", O_WRONLY | O_APPEND, 0) == 0);
    char *shell[] = {"sh", "-c", "printf ' next'", NULL};
    CHECK(posix_spawn(&pid, "/bin/sh", &actions, NULL, shell, environ) == 0);
    wait_for(pid, 0);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    result = open("result", O_RDONLY);
    CHECK(result >= 0);
    expect_bytes(result, "child next");
    CHECK(close(result) == 0);
    umask(mask);
    puts("spawn-addopen-ok");
    return 0;
}
