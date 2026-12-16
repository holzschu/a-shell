// Link with -Wl,--wrap=fcntl. Preview 1 fdstat exposes status flags, not
// per-descriptor flags or descriptor duplication. Use the process runtime.
#include <ashell/process.h>
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <unistd.h>

_Static_assert(FD_CLOEXEC == 1, "ashell_v1 descriptor flag encoding");
extern int __real_fcntl(int, int, ...);

int __wrap_fcntl(int fd, int operation, ...) {
    switch (operation) {
    case F_GETFD:
    case F_SETFD: {
        int flags = -1;
        if (operation == F_SETFD) {
            va_list args;
            va_start(args, operation);
            flags = va_arg(args, int) & FD_CLOEXEC;
            va_end(args);
        }
        int32_t result = ashell_process_fd_flags(fd, flags);
        if (result < 0) {
            errno = -result;
            return -1;
        }
        return result;
    }
    case F_DUPFD:
    case F_DUPFD_CLOEXEC: {
        va_list args;
        va_start(args, operation);
        int minimum = va_arg(args, int);
        va_end(args);
        int32_t result = ashell_process_dup(fd, minimum);
        if (result < 0) {
            errno = -result;
            return -1;
        }
        if (operation == F_DUPFD_CLOEXEC) {
            int32_t error = ashell_process_fd_flags(result, FD_CLOEXEC);
            if (error < 0) {
                close(result);
                errno = -error;
                return -1;
            }
        }
        return result;
    }
    case F_SETFL: {
        va_list args;
        va_start(args, operation);
        int flags = va_arg(args, int);
        va_end(args);
        return __real_fcntl(fd, operation, flags);
    }
    default:
        // On the supported SDK, F_GETFL needs no argument and all remaining
        // commands reject without consuming one (fcntl.c in wasi-libc 34).
        return __real_fcntl(fd, operation);
    }
}
