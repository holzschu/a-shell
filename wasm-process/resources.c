#include <ashell/process.h>
#include <errno.h>
#include <limits.h>
#include <sys/resource.h>
#include <sys/stat.h>

static int control(int operation, id_t target, int value) {
    if (target > INT32_MAX) {
        errno = ESRCH;
        return -1;
    }
    int result = ashell_process_control(operation, (int32_t)target, value);
    if (result >= 0) return result;
    errno = -result;
    return -1;
}

mode_t umask(mode_t mask) {
    return (mode_t)control(ASHELL_PROCESS_UMASK, 0, mask & 0777);
}

int getrlimit(int resource, struct rlimit *limits) {
    (void)resource;
    (void)limits;
    // No POSIX limit values are available for an individual WASI guest.
    errno = EINVAL;
    return -1;
}

int setrlimit(int resource, const struct rlimit *limits) {
    if (resource < 0 || resource > RLIMIT_AS) { errno = EINVAL; return -1; }
    if (!limits) { errno = EFAULT; return -1; }
    errno = limits->rlim_cur > limits->rlim_max ? EINVAL : EPERM;
    return -1;
}

int getpriority(int which, id_t target) {
    if (which != PRIO_PROCESS) {
        errno = which == PRIO_PGRP || which == PRIO_USER ? ENOTSUP : EINVAL;
        return -1;
    }
    int result = control(ASHELL_PROCESS_GETPRIORITY, target, 0);
    return result < 0 ? -1 : result - ASHELL_PRIORITY_BIAS;
}

int setpriority(int which, id_t target, int priority) {
    if (which != PRIO_PROCESS) {
        errno = which == PRIO_PGRP || which == PRIO_USER ? ENOTSUP : EINVAL;
        return -1;
    }
    return control(ASHELL_PROCESS_SETPRIORITY, target, priority);
}
