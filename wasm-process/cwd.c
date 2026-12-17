// Link only on runtimes with a pinned cwd and the Preview 1 cwd selector.
// Wrap chdir and both wasi-libc relative path resolvers.
#include <errno.h>
#include <limits.h>
#include <stdlib.h>
#include <string.h>
#include <wasi/libc-find-relpath.h>

#include <ashell/process.h>

int __real___wasilibc_find_relpath(const char *path, const char **prefix,
                                  char **relative, size_t capacity);

int __real___wasilibc_find_relpath_alloc(const char *path, const char **prefix,
                                        char **relative, size_t *capacity, int can_realloc);

static int pinned_path(const char *path, const char **prefix, char **relative,
                       size_t *capacity, int can_realloc) {
    if (!*path || *path == '/') return 0;
    int pinned = ashell_process_has_cwd();
    if (pinned < 0) {
        errno = -pinned;
        return -1;
    }
    if (!pinned) return 0;
    size_t length = strlen(path) + 1;
    if (length > *capacity) {
        if (!can_realloc) {
            errno = ERANGE;
            return -1;
        }
        char *next = realloc(*relative, length);
        if (!next) return -1;
        *relative = next;
        *capacity = length;
    }
    memmove(*relative, path, length);
    if (prefix) *prefix = "";
    return ASHELL_PROCESS_CWD;
}

int __wrap___wasilibc_find_relpath(const char *path, const char **prefix,
                                  char **relative, size_t capacity) {
    int result = pinned_path(path, prefix, relative, &capacity, 0);
    return result ? result : __real___wasilibc_find_relpath(path, prefix, relative, capacity);
}

int __wrap___wasilibc_find_relpath_alloc(const char *path, const char **prefix,
                                        char **relative, size_t *capacity, int can_realloc) {
    int result = pinned_path(path, prefix, relative, capacity, can_realloc);
    return result ? result : __real___wasilibc_find_relpath_alloc(path, prefix, relative, capacity, can_realloc);
}

int __wrap_chdir(const char *path) {
    if (!*path) {
        errno = ENOENT;
        return -1;
    }
    const char *prefix;
    char buffer[PATH_MAX];
    char *relative = buffer;
    int dir = __wrap___wasilibc_find_relpath(path, &prefix, &relative, sizeof(buffer));
    if (dir < 0) return -1;
    int result = ashell_process_chdir_at(dir, relative, strlen(relative));
    if (result < 0) {
        errno = -result;
        return -1;
    }
    return 0;
}
