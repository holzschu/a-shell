#ifndef ASHELL_PROCESS_GRANT_H
#define ASHELL_PROCESS_GRANT_H

#include "ProcessDescriptors.h"
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>

// A directory label names a guest preopen, not a host path.
enum {
    ASHELL_GRANT_DIRECTORY = 0x100,
    ASHELL_GRANT_ACCESS_EXPLICIT = 0x200,
    ASHELL_GRANT_READ = 0x400,
    ASHELL_GRANT_WRITE = 0x800,
    ASHELL_GRANT_LABEL_LIMIT = 128 * 1024
};

typedef struct ashell_process_grant_slot {
    ashell_process_descriptor descriptor;
    const char *label;
} ashell_process_grant_slot;

typedef struct ashell_owned_process_grant {
    ashell_process_grant_slot slots[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
    size_t count;
    int cwd;
} ashell_owned_process_grant;

static inline void ashell_close_process_grant(ashell_owned_process_grant *grant) {
    for (size_t i = 0; i < grant->count; i++) {
        if (grant->slots[i].descriptor.fd >= 0) close(grant->slots[i].descriptor.fd);
        free((void *)grant->slots[i].label);
    }
    if (grant->cwd >= 0) close(grant->cwd);
    grant->count = 0;
    grant->cwd = -1;
}

// Sources and their labels are borrowed. On success the recipient owns all
// copies, including cwd when supplied. Missing slots are never synthesized.
static inline int ashell_copy_exact_process_grant(const ashell_process_grant_slot *slots,
                                                  size_t count, int cwd,
                                                  ashell_owned_process_grant *destination) {
    if (!destination) return EINVAL;
    destination->count = 0;
    destination->cwd = -1;
    if (count > ASHELL_PROCESS_DESCRIPTOR_LIMIT) return E2BIG;
    if ((count && !slots) || cwd < -1) return EINVAL;
    const int access = ASHELL_GRANT_READ | ASHELL_GRANT_WRITE;
    const int known = FD_CLOEXEC | ASHELL_GRANT_DIRECTORY | ASHELL_GRANT_ACCESS_EXPLICIT | access;
    size_t label_lengths[ASHELL_PROCESS_DESCRIPTOR_LIMIT] = {0};
    size_t remaining = ASHELL_GRANT_LABEL_LIMIT;
    struct stat status;
    for (size_t i = 0; i < count; i++) {
        const ashell_process_descriptor entry = slots[i].descriptor;
        const int directory = entry.flags & ASHELL_GRANT_DIRECTORY;
        const int explicit_access = entry.flags & ASHELL_GRANT_ACCESS_EXPLICIT;
        if (entry.slot < 0 || (i && slots[i-1].descriptor.slot >= entry.slot) || (entry.flags & ~known) ||
            (!explicit_access && (entry.flags & access)) || (directory && explicit_access) || (!directory && slots[i].label))
            return EINVAL;
        if (slots[i].label) {
            size_t length = strnlen(slots[i].label, remaining);
            if (length == remaining) return E2BIG;
            if (length == 0) return EINVAL;
            label_lengths[i] = length + 1;
            remaining -= length + 1;
        }
        if (fstat(entry.fd, &status) < 0) return errno;
        if (!!directory != !!S_ISDIR(status.st_mode)) return directory ? ENOTDIR : EISDIR;
        if (explicit_access) {
            int native = fcntl(entry.fd, F_GETFL);
            if (native < 0) return errno;
            int mode = native & O_ACCMODE;
            if (((entry.flags & ASHELL_GRANT_READ) && mode == O_WRONLY) ||
                ((entry.flags & ASHELL_GRANT_WRITE) && mode == O_RDONLY)) return EACCES;
        }
    }
    if (cwd >= 0) {
        if (fstat(cwd, &status) < 0) return errno;
        if (!S_ISDIR(status.st_mode)) return ENOTDIR;
    }

    int error;
    for (size_t i = 0; i < count; i++) {
        int fd = fcntl(slots[i].descriptor.fd, F_DUPFD_CLOEXEC, 5);
        if (fd < 0) { error = errno; goto failed; }
        destination->slots[i] = slots[i];
        destination->slots[i].descriptor.fd = fd;
        destination->slots[i].label = NULL;
        destination->count++;
        if (label_lengths[i]) {
            char *name = malloc(label_lengths[i]);
            if (!name) { error = ENOMEM; goto failed; }
            memcpy(name, slots[i].label, label_lengths[i]);
            destination->slots[i].label = name;
        }
    }
    if (cwd >= 0) {
        destination->cwd = fcntl(cwd, F_DUPFD_CLOEXEC, 5);
        if (destination->cwd < 0) { error = errno; goto failed; }
    }
    return 0;
failed:
    ashell_close_process_grant(destination);
    return error;
}

#endif
