// SPDX-License-Identifier: 0BSD
#include <unistd.h>

int main(void) {
    char byte;
    if (read(STDIN_FILENO, &byte, 1) != 0) return 112;
    if (write(STDOUT_FILENO, "first-eof\n", 10) != 10) return 115;
    if (read(STDIN_FILENO, &byte, 1) != 1) return 113;
    return byte == 'R' ? 0 : 116;
}
