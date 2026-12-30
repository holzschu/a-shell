#include <sys/wait.h>
#include <unistd.h>
#include <errno.h>
#include <limits.h>
#include <spawn.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

extern char **environ;

int main(int argc, char **argv) {
    if (argc == 2 && !strcmp(argv[1], "pipe-eof")) {
        int fds[2];
        if (pipe(fds)) return 80;
        pid_t child = fork();
        if (child < 0) return 81;
        if (!child) {
            if (close(fds[1])) _exit(82);
            char byte;
            if (read(fds[0], &byte, 1) != 1 || byte != 'x') _exit(83);
            // A retained copy of the writer in the worker keeps this read blocked.
            _exit(read(fds[0], &byte, 1) == 0 ? 0 : 84);
        }
        if (close(fds[0]) || write(fds[1], "x", 1) != 1 || close(fds[1])) return 85;
        int status;
        if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 86;
        return WEXITSTATUS(status);
    }
    if (argc == 2 && !strcmp(argv[1], "wasm3")) {
        char *args[] = {"alias", "--version", NULL};
        execvp("tree", args);
        perror("execvp tree");
        return 84;
    }
    if (argc == 2 && !strcmp(argv[1], "appdir")) {
        const char *appdir = getenv("APPDIR");
        char path[PATH_MAX];
        if (!appdir) return 80;
        int length = snprintf(path, sizeof(path), "%s/bin/ls", appdir);
        if (length < 0 || (size_t)length >= sizeof(path)) return 80;
        char *args[] = {"alias", "-d", ".", NULL};
        pid_t child;
        int error = posix_spawn(&child, path, NULL, NULL, args, environ);
        if (error) {
            fprintf(stderr, "posix_spawn %s: %s\n", path, strerror(error));
            return 81;
        }
        int status;
        if (waitpid(child, &status, 0) != child || status != 0) return 82;
        execv(path, args);
        perror("execv ls");
        return 83;
    }
    if (argc == 2 && !strcmp(argv[1], "groups")) {
        pid_t parent = getpid();
        if (parent <= 0 || getpgrp() != parent || getsid(0) != parent) return 70;
        int release[2];
        if (pipe(release)) return 76;
        pid_t child = fork();
        if (child < 0) return 71;
        if (!child) {
            if (getpid() == parent || getppid() != parent) _exit(72);
            if (getpgrp() != parent || getsid(0) != parent) _exit(73);
            close(release[1]);
            char byte;
            _exit(read(release[0], &byte, 1) == 1 ? 0 : 77);
        }
        // The parent must still see the child in its own process domain.
        close(release[0]);
        int shared = getpgid(child) == parent;
        if (write(release[1], "x", 1) != 1) return 78;
        close(release[1]);
        int status;
        if (waitpid(child, &status, 0) != child || !WIFEXITED(status)) return 74;
        return shared ? WEXITSTATUS(status) : 79;
    }
    char *args[] = {"alias", "", "two words; $HOME", NULL};
    if (argc == 2 && !strcmp(argv[1], "direct")) {
        char *denied[] = {"echo", "unexpected", NULL};
        execv("/tmp/echo", denied);
        if (errno != ENOENT) return 75;
        execvp("echo", args);
        return 100 + errno;
    }
    int channel[2];
    if (argc > 1 && pipe(channel) < 0) return 50;
    pid_t pid = fork();
    if (pid < 0) return 54;
    if (!pid) {
        if (argc > 1) {
            close(channel[0]);
            if (dup2(channel[1], STDOUT_FILENO) < 0) _exit(51);
            close(channel[1]);
        }
        execvp("echo", args);
        _exit(100 + errno);
    }
    if (argc > 1) {
        // Read through EOF before reaping, as a consumer of a pipeline does.
        close(channel[1]);
        char buffer[128];
        ssize_t n;
        while ((n = read(channel[0], buffer, sizeof(buffer))) > 0) {
            if (write(STDOUT_FILENO, buffer, n) != n) return 52;
        }
        if (n < 0) return 53;
        close(channel[0]);
    }
    int status;
    if (waitpid(pid, &status, 0) != pid) return 60;
    if (!WIFEXITED(status)) return 61;
    return WEXITSTATUS(status);
}
