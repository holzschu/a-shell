// SPDX-License-Identifier: 0BSD
#include <fcntl.h>
#include <unistd.h>

static int record(const char *path, char value) {
    int fd = open(path, O_WRONLY | O_CREAT | O_TRUNC, 0600);
    if (fd < 0) return 0;
    int ok = write(fd, &value, 1) == 1;
    return close(fd) == 0 && ok;
}

int main(int argc, char **argv) {
    (void)argv;
    const char expected = argc > 1 ? 'A' : '0';
    if (!record("ready", '1')) return 19;
    char bytes[4];
    ssize_t first = read(STDIN_FILENO, bytes, sizeof bytes);
    const char actual = first == 0 ? '0' : first == 1 ? bytes[0] : 'X';
    if (!record("first", actual) || actual != expected) return 20;
    char byte;
    ssize_t second = read(STDIN_FILENO, &byte, 1);
    if (!record("second", second == 1 ? byte : 'X') || second != 1 || byte != 'R') return 21;
    return 0;
}
