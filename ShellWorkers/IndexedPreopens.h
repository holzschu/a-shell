#ifndef ASHELL_INDEXED_PREOPENS_H
#define ASHELL_INDEXED_PREOPENS_H

#include <errno.h>
#include <fcntl.h>
#include <limits.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// Derive a relative lookup from the held directories, then verify the object
// beneath the grant. A name match alone cannot detect a replaced directory.
static inline int ashell_check_indexed_directory(int directory, int root) {
    char path[PATH_MAX], base[PATH_MAX];
    if (fcntl(directory, F_GETPATH, path) < 0 || fcntl(root, F_GETPATH, base) < 0) return errno;
    if (!strcmp(base, "/")) return EACCES;
    struct stat held, resolved;
    if (fstat(directory, &held)) return errno;
    if (!S_ISDIR(held.st_mode)) return ENOTDIR;
    if (!strcmp(path, base)) {
        if (fstat(root, &resolved)) return errno;
    } else {
        size_t length = strlen(base);
        if (strncmp(path, base, length) || path[length] != '/') return EPERM;
        if (fstatat(root, path + length + 1, &resolved, AT_RESOLVE_BENEATH)) return errno;
    }
    return held.st_dev == resolved.st_dev && held.st_ino == resolved.st_ino ? 0 : ESTALE;
}

// Use the retained root when present. The interpreter owns both new descriptors.
static inline int ashell_open_indexed_preopens(int anchor, int *cwd, int *root) {
    int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (directory < 0) return errno;
    int absolute = openat(anchor >= 0 ? anchor : directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    if (absolute < 0) {
        int error = errno;
        close(directory);
        return error;
    }
    *cwd = directory;
    *root = absolute;
    return 0;
}

#endif
