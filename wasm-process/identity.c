#include <ashell/process.h>
#include <errno.h>
#include <stdlib.h>
#include <unistd.h>

static uint32_t identity(unsigned index) {
    uint32_t ids[4];
    // The POSIX identity getters have no error return. Fail closed rather
    // than claim an identity on a host that failed the required ABI call.
    if (ashell_process_identity(ids) != 0) abort();
    return ids[index];
}

uid_t getuid(void) { return identity(0); }
uid_t geteuid(void) { return identity(1); }
gid_t getgid(void) { return identity(2); }
gid_t getegid(void) { return identity(3); }

static int unchanged_id(uint32_t target, unsigned real, unsigned effective) {
    uint32_t ids[4];
    int32_t result = ashell_process_identity(ids);
    if (result != 0) {
        errno = result < 0 ? -result : EIO;
        return -1;
    }
    // There are no mutable guest credentials. Reject requests that would
    // change either ID rather than reporting a successful privilege drop.
    if (target != ids[real] || target != ids[effective]) {
        errno = EPERM;
        return -1;
    }
    return 0;
}

int setuid(uid_t uid) { return unchanged_id(uid, 0, 1); }
int seteuid(uid_t uid) { return unchanged_id(uid, 1, 1); }
int setgid(gid_t gid) { return unchanged_id(gid, 2, 3); }
int setegid(gid_t gid) { return unchanged_id(gid, 3, 3); }
