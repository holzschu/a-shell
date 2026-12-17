// SPDX-License-Identifier: 0BSD
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>
#include <wasi/api.h>

int main(void) {
    const int redirections[] = {
        O_WRONLY | O_CREAT | O_TRUNC,
        O_WRONLY | O_CREAT | O_APPEND,
    };
    for (unsigned i = 0; i < sizeof(redirections) / sizeof(redirections[0]); ++i) {
        int fd = open("/dev/tty", redirections[i], 0600);
        if (fd < 0) {
            perror("redirect /dev/tty");
            return 1;
        }
        __wasi_fdstat_t stat;
        __wasi_errno_t error = __wasi_fd_fdstat_get(fd, &stat);
        if (error || stat.fs_filetype != __WASI_FILETYPE_CHARACTER_DEVICE ||
            !(stat.fs_rights_base & __WASI_RIGHTS_FD_WRITE) || (stat.fs_rights_base & __WASI_RIGHTS_FD_READ)) {
            fprintf(stderr, "unexpected redirected terminal metadata for row %u (WASI error %u)\n", i, error);
            return 2;
        }
        if (write(fd, "tty\n", 4) != 4 || close(fd) < 0) {
            perror("write /dev/tty");
            return 5;
        }
    }
    int fd = open("/dev/tty", O_WRONLY | O_CREAT | O_EXCL, 0600);
    if (fd >= 0 || errno != EEXIST) return 3;
    fd = open("/dev/tty", O_RDONLY | O_DIRECTORY);
    if (fd >= 0 || errno != ENOTDIR) return 4;
    fd = open("/dev/tty", O_RDWR);
    if (fd >= 0 || errno != ENOTSUP) return 6;
    fd = open("/dev/tty", O_RDONLY);
    char input = 0;
    if (fd < 0 || read(fd, &input, 1) != 1 || input != 'R' || close(fd) < 0) return 7;
    return 0;
}
