// Exercise the exported terminal adapter with a real Simulator PTY.
#include <dlfcn.h>
#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <termios.h>
#include <unistd.h>
#include <util.h>

int main(void) {
    typedef int (*terminal_fn)(int, int, int, void *, uint64_t *);
    terminal_fn terminal = (terminal_fn)dlsym(RTLD_DEFAULT, "ashell_terminal_attributes");
    if (!terminal) {
        fputs("ashell_terminal_attributes unavailable\n", stderr);
        return 66;
    }
    int master, slave;
    if (openpty(&master, &slave, NULL, NULL, NULL)) return 1;
    struct termios original, observed;
    uint8_t wire[44];
    uint32_t flags;
    if (tcgetattr(slave, &original) || terminal(slave, 0, 0, wire, NULL)) return 2;
    memcpy(&flags, wire + 12, sizeof(flags));
    if (flags != (uint32_t)original.c_lflag) return 3;
    flags ^= ECHO;
    memcpy(wire + 12, &flags, sizeof(flags));
    if (terminal(slave, 1, TCSANOW, wire, NULL)) return 4;
    int error = tcgetattr(slave, &observed);
    if (tcsetattr(slave, TCSANOW, &original) || error || observed.c_lflag != (original.c_lflag ^ ECHO)) return 5;
    flags = (uint32_t)original.c_lflag ^ ISIG;
    memcpy(wire + 12, &flags, sizeof(flags));
    if (terminal(slave, 1, TCSANOW, wire, NULL) != -ENOTSUP) return 6;

    // A flushed update must not consume input when validation rejects it.
    typedef int (*drained_fn)(int, int, void *);
    drained_fn set_drained = (drained_fn)dlsym(RTLD_DEFAULT, "ashell_terminal_set_drained");
    struct termios noncanonical = original;
    noncanonical.c_lflag &= ~(ICANON | ECHO);
    noncanonical.c_cc[VMIN] = 0;
    noncanonical.c_cc[VTIME] = 0;
    if (!set_drained || tcsetattr(slave, TCSANOW, &noncanonical) || write(master, "x", 1) != 1) return 9;
    struct pollfd ready = { .fd = slave, .events = POLLIN };
    if (poll(&ready, 1, 1000) != 1 || !(ready.revents & POLLIN) || tcdrain(slave)) return 10;
    if (terminal(slave, 0, 0, wire, NULL)) return 11;
    flags = (uint32_t)noncanonical.c_lflag ^ ISIG;
    memcpy(wire + 12, &flags, sizeof(flags));
    if (set_drained(slave, TCSAFLUSH, wire) != -ENOTSUP || poll(&ready, 1, 0) != 1) return 12;
    flags = (uint32_t)noncanonical.c_lflag | ECHO;
    memcpy(wire + 12, &flags, sizeof(flags));
    if (set_drained(slave, TCSAFLUSH, wire) || poll(&ready, 1, 0) != 0 ||
        tcgetattr(slave, &observed) || observed.c_lflag != flags || tcsetattr(slave, TCSANOW, &original)) return 13;

    struct stat actual;
    uint64_t device = UINT64_MAX;
    if (fstat(slave, &actual) || terminal(slave, 2, 0, NULL, &device) || device != (uint32_t)actual.st_rdev) return 7;
    int redirected = open("/dev/null", O_RDONLY);
    if (redirected < 0 || terminal(redirected, 0, 0, wire, NULL) != -ENOTTY ||
        terminal(redirected, 2, 0, NULL, &device) != -ENOTTY || terminal(-1, 0, 0, wire, NULL) != -EBADF) return 8;
    close(redirected);
    close(slave);
    close(master);
    puts("terminal-adapter-ok");
    return 0;
}
