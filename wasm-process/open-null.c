// SPDX-License-Identifier: 0BSD
// Preserve the lowest-slot stdin reopen for the exact null device. The usual
// open still decides whether the guest has authority to access the device.
#include <errno.h>
#include <fcntl.h>
#include <stdarg.h>
#include <string.h>
#include <unistd.h>

int __real_open(const char *path, int flags, ...);

int __wrap_open(const char *path, int flags, ...) {
    if (flags & O_CREAT) {
        va_list args;
        va_start(args, flags);
        mode_t mode = va_arg(args, mode_t);
        va_end(args);
        return __real_open(path, flags, mode);
    }
    int fd = __real_open(path, flags);
    if (fd <= 0 || (flags != O_RDONLY && flags != O_WRONLY && flags != O_RDWR) ||
        strcmp(path, "/dev/null") != 0) return fd;
    int saved_errno = errno;
    if (fcntl(STDIN_FILENO, F_GETFD) < 0 && errno == EBADF) {
        int target = dup2(fd, STDIN_FILENO);
        if (target < 0) saved_errno = errno;
        close(fd);
        fd = target;
    }
    errno = saved_errno;
    return fd;
}
