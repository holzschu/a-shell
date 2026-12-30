#ifdef __APPLE__
#define _DARWIN_C_SOURCE
#endif
#define _POSIX_C_SOURCE 200809L
#include <errno.h>
#include <fcntl.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

#define CHECK(condition) do { \
    if (!(condition)) { \
        fprintf(stderr, "line %d: %s (errno=%d)\n", __LINE__, #condition, errno); \
        exit(1); \
    } \
} while (0)

enum { fd_limit = 256, launches = 12 };

static int is_open(int fd)
{
    if (fcntl(fd, F_GETFD) >= 0) return 1;
    CHECK(errno == EBADF);
    return 0;
}

static void launch(const char *image)
{
    int output[2];
    CHECK(pipe(output) == 0);
    posix_spawn_file_actions_t actions;
    CHECK(posix_spawn_file_actions_init(&actions) == 0);
    CHECK(posix_spawn_file_actions_adddup2(&actions, output[1], STDOUT_FILENO) == 0);
    CHECK(posix_spawn_file_actions_addclose(&actions, output[0]) == 0);
    CHECK(posix_spawn_file_actions_addclose(&actions, output[1]) == 0);

    pid_t pid;
    char *args[] = { "posix-fds", "child", NULL };
    char *env[] = { NULL };
    int error = posix_spawn(&pid, image, &actions, NULL, args, env);
    CHECK(posix_spawn_file_actions_destroy(&actions) == 0);
    if (error) {
        fprintf(stderr, "posix_spawn returned %d\n", error);
        exit(1);
    }
    CHECK(close(output[1]) == 0);
    int status;
    CHECK(waitpid(pid, &status, 0) == pid);
    CHECK(WIFEXITED(status) && WEXITSTATUS(status) == 42);
    char byte;
    CHECK(read(output[0], &byte, 1) == 1 && byte == 'F');
    CHECK(read(output[0], &byte, 1) == 0);
    CHECK(close(output[0]) == 0);
}

int main(int argc, char **argv)
{
    CHECK(argc >= 2);
    if (strcmp(argv[1], "child") == 0) {
        CHECK(write(STDOUT_FILENO, "F", 1) == 1);
        return 42;
    }
    if (strcmp(argv[1], "runtime-exit") == 0) {
        puts("ok runtime-exit");
        return 23;
    }
    if (strcmp(argv[1], "absolute-home") == 0) {
        CHECK(argc == 3 && argv[2][0] == '/');
        CHECK(mkdir(argv[2], 0700) == 0);
        CHECK(mkdir("relative-dir", 0700) == 0);
        puts("ok absolute-home");
        return 0;
    }
    CHECK(argc == 3 && strcmp(argv[1], "fd-launches") == 0);
    CHECK(is_open(STDIN_FILENO) && is_open(STDOUT_FILENO) && is_open(STDERR_FILENO));
    int before[fd_limit];
    for (int fd = 0; fd < fd_limit; ++fd) before[fd] = is_open(fd);
    for (int i = 0; i < launches; ++i) {
        launch(argv[2]);
    }
    CHECK(waitpid(-1, NULL, WNOHANG) == -1 && errno == ECHILD);
    for (int fd = 0; fd < fd_limit; ++fd) {
        int after = is_open(fd);
        if (after != before[fd]) {
            fprintf(stderr, "fd %d: open before=%d after=%d\n", fd, before[fd], after);
            return 1;
        }
    }
    puts("ok fd-launches");
    return 0;
}
