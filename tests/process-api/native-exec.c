#include <sys/wait.h>
#include <unistd.h>
#include <errno.h>
int main(int argc, char **argv) {
    (void)argv;
    char *args[] = {"alias", "", "two words; $HOME", NULL};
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
