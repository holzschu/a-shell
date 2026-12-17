#include <ashell/tty.h>
#include <errno.h>
#include <stddef.h>
#include <string.h>
#include <termios.h>
#include <unistd.h>
#include <wasi/api.h>

_Static_assert(sizeof(struct termios) == 44 && offsetof(struct termios, c_ispeed) == 36 &&
               offsetof(struct termios, c_ospeed) == 40,
               "ashell_v1 termios wire layout");

static int valid_speed(speed_t speed) {
    switch (speed) {
    case B0: case B50: case B75: case B110: case B134: case B150:
    case B200: case B300: case B600: case B1200: case B1800: case B2400:
    case B4800: case B7200: case B9600: case B14400: case B19200: case B28800:
    case B38400: case B57600: case B76800: case B115200: case B230400:
        return 1;
    default:
        return 0;
    }
}

speed_t cfgetispeed(const struct termios *attrs) { return attrs->c_ispeed; }
speed_t cfgetospeed(const struct termios *attrs) { return attrs->c_ospeed; }

int cfsetispeed(struct termios *attrs, speed_t speed) {
    if (!attrs) { errno = EFAULT; return -1; }
    if (!valid_speed(speed)) { errno = EINVAL; return -1; }
    attrs->c_ispeed = speed;
    return 0;
}

int cfsetospeed(struct termios *attrs, speed_t speed) {
    if (!attrs) { errno = EFAULT; return -1; }
    if (!valid_speed(speed)) { errno = EINVAL; return -1; }
    attrs->c_ospeed = speed;
    return 0;
}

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

// The guest terminal ABI has no queue or output flow operations.
static int tty_line_control(int fd, int permitted_noop) {
    struct termios attrs;
    if (tcgetattr(fd, &attrs) != 0) return -1;
    if (permitted_noop) return 0;
    errno = ENOTSUP;
    return -1;
}

int tcflush(int fd, int queue) {
    if (queue != TCIFLUSH && queue != TCOFLUSH && queue != TCIOFLUSH) {
        errno = EINVAL;
        return -1;
    }
    return tty_line_control(fd, 0);
}

int tcdrain(int fd) { return tty_line_control(fd, 0); }

int tcflow(int fd, int action) {
    if (action < TCOOFF || action > TCION) { errno = EINVAL; return -1; }
    // POSIX permits a pseudo-terminal to omit START/STOP byte transmission.
    return tty_line_control(fd, action == TCIOFF || action == TCION);
}

int tcsendbreak(int fd, int duration) {
    // The guest's virtual terminal does not use asynchronous serial I/O.
    (void)duration;
    return tty_line_control(fd, 1);
}

int isatty(int fd) {
    struct termios attributes;
    if (tcgetattr(fd, &attributes) == 0) return 1;
    // Older hosts do not provide terminal control. Retain WASI's device
    // fallback there, but never mistake a redirected host stream for a TTY.
    if (errno != ENOTSUP && errno != ENOSYS) return 0;
    __wasi_fdstat_t stat;
    __wasi_errno_t error = __wasi_fd_fdstat_get(fd, &stat);
    if (!error && stat.fs_filetype == __WASI_FILETYPE_CHARACTER_DEVICE) return 1;
    errno = error ? error : ENOTTY;
    return 0;
}

pid_t tcgetpgrp(int fd) { return tty(ASHELL_TTY_GETPGRP, fd, 0, NULL); }
int tcsetpgrp(int fd, pid_t group) { return tty(ASHELL_TTY_SETPGRP, fd, group, NULL); }

#define GUEST_TTY_NAME "/dev/tty"

int ttyname_r(int fd, char *name, size_t length) {
    struct termios attrs;
    if (tcgetattr(fd, &attrs) != 0) return errno;
    if (length < sizeof(GUEST_TTY_NAME)) return ERANGE;
    if (!name) return EFAULT;
    memcpy(name, GUEST_TTY_NAME, sizeof(GUEST_TTY_NAME));
    return 0;
}

char *ttyname(int fd) {
    static char name[sizeof(GUEST_TTY_NAME)];
    int result = ttyname_r(fd, name, sizeof(name));
    if (result == 0) return name;
    errno = result;
    return NULL;
}
