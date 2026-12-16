#include <ashell/tty.h>
#include <errno.h>
#include <stddef.h>
#include <termios.h>

_Static_assert(sizeof(struct termios) == 44 && offsetof(struct termios, c_ispeed) == 36,
               "ashell_v1 termios wire layout");

static int tty(int operation, int fd, int value, struct termios *attrs) {
    int32_t result = ashell_process_tty(operation, fd, value, attrs);
    if (result >= 0) return result;
    errno = -result;
    return -1;
}

int tcgetattr(int fd, struct termios *attrs) {
    if (!attrs) { errno = EFAULT; return -1; }
    return tty(ASHELL_TTY_GETATTR, fd, 0, attrs);
}

int tcsetattr(int fd, int action, const struct termios *attrs) {
    if (action < TCSANOW || action > TCSAFLUSH) { errno = EINVAL; return -1; }
    if (!attrs) { errno = EFAULT; return -1; }
    struct termios input = *attrs;
    return tty(ASHELL_TTY_SETATTR, fd, action, &input);
}

pid_t tcgetpgrp(int fd) { return tty(ASHELL_TTY_GETPGRP, fd, 0, NULL); }
int tcsetpgrp(int fd, pid_t group) { return tty(ASHELL_TTY_SETPGRP, fd, group, NULL); }
