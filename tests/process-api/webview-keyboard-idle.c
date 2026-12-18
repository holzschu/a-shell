#include <errno.h>
#include <fcntl.h>
#include <poll.h>
#include <time.h>
#include <unistd.h>

int main(void) {
    char byte;
    int fd = open("/fixture", O_RDONLY);
    if (fd < 0 || read(fd, &byte, 1) != -1 || errno != EIO) return 39;
    if (close(fd) != 0) return 40;
    if (write(1, "a", 1) != 0 || write(1, "b", 1) != 0) return 41;

    struct timespec start, end;
    if (clock_gettime(CLOCK_MONOTONIC, &start) != 0 ||
        poll(NULL, 0, 20) != 0 ||
        clock_gettime(CLOCK_MONOTONIC, &end) != 0) return 42;
    long long elapsed = (end.tv_sec - start.tv_sec) * 1000000000LL + end.tv_nsec - start.tv_nsec;
    if (elapsed < 20000000) return 43;
    if (read(0, &byte, 1) != 1 || byte != 'k') return 44;
    return 0;
}
