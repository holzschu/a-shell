#include <errno.h>
#include <grp.h>
#include <pwd.h>
#include <stddef.h>
#include <unistd.h>

// Preview 1 exposes no guest account database. Report "not found" without
// changing errno or guessing names for numeric IDs from file metadata.
struct passwd *getpwnam(const char *name) { (void)name; return NULL; }
struct passwd *getpwuid(uid_t id) { (void)id; return NULL; }
struct group *getgrnam(const char *name) { (void)name; return NULL; }
struct group *getgrgid(gid_t id) { (void)id; return NULL; }

int getgroups(int size, gid_t groups[]) {
    (void)groups;
    // The identity ABI supplies primary IDs, not supplementary groups.
    errno = size < 0 ? EINVAL : ENOTSUP;
    return -1;
}

char *getlogin(void) {
    // A guest terminal does not establish an authenticated login session.
    errno = ENXIO;
    return NULL;
}
