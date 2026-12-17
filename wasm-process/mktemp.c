#include <errno.h>
#include <stdlib.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

char *mktemp(char *pattern) {
    static const char alphabet[] =
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-";
    size_t length = strlen(pattern);
    if (length < 6 || memcmp(pattern + length - 6, "XXXXXX", 6) != 0) {
        errno = EINVAL;
        goto fail;
    }

    char *suffix = pattern + length - 6;
    for (unsigned attempt = 0; attempt < 128; attempt++) {
        unsigned char entropy[6];
        if (getentropy(entropy, sizeof(entropy))) goto fail;
        for (size_t i = 0; i < sizeof(entropy); i++)
            suffix[i] = alphabet[entropy[i] & 63];

        struct stat st;
        // Legacy mktemp names a path but never creates it. lstat also counts
        // a dangling symlink as occupied.
        if (lstat(pattern, &st) != 0) {
            if (errno == ENOENT) return pattern;
            goto fail;
        }
    }
    errno = EEXIST;

fail:
    pattern[0] = '\0';
    return NULL;
}
