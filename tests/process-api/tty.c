#include <errno.h>
#include <stddef.h>
#include <stdio.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>

int main(int argc, char **argv) {
    struct termios original, changed, observed;
    if (tcgetattr(-1, &original) != -1 || errno != EBADF) return 1;
    if (tcgetpgrp(-1) != -1 || errno != EBADF) return 2;
    if (tcgetattr(STDIN_FILENO, NULL) != -1 || errno != EFAULT) return 3;
    if (argc > 1 && !strcmp(argv[1], "-")) {
        if (tcgetattr(STDIN_FILENO, &original) != -1 || errno != ENOTTY) return 4;
        if (tcgetpgrp(STDIN_FILENO) != -1 || errno != ENOTTY) return 5;
        puts("process-tty-redirect-ok");
        return 0;
    }
    pid_t group = tcgetpgrp(STDIN_FILENO);
    if (group <= 0 || tcgetpgrp(STDOUT_FILENO) != group) return 6;
    if (tcsetpgrp(STDIN_FILENO, 999) != -1 || errno != EPERM) return 7;
    if (tcsetpgrp(STDIN_FILENO, group) || tcgetpgrp(STDOUT_FILENO) != group) return 8;
    if (tcgetattr(STDIN_FILENO, &original)) return 9;
    changed = original;
    changed.c_lflag ^= ECHO;
    if (tcsetattr(STDIN_FILENO, TCSADRAIN, &changed)) return 10;
    int result = tcgetattr(STDOUT_FILENO, &observed);
    if (tcsetattr(STDIN_FILENO, TCSAFLUSH, &original) || result || observed.c_lflag != changed.c_lflag) return 11;
    if (tcsetattr(STDIN_FILENO, TCSANOW, &original)) return 12;
    puts("process-tty-ok");
    return 0;
}
