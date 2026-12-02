#include <unistd.h>

int main(void) {
    char bytes[4];
    if (read(0, bytes, sizeof bytes) != 0) return 20;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'B' || bytes[1] != '\n') return 21;
    if (read(0, bytes, sizeof bytes) != 1 || bytes[0] != 'A') return 22;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'C' || bytes[1] != '\n') return 23;
    return 0;
}
