#include <unistd.h>

int main(void) {
    char bytes[4];
    if (read(0, bytes, sizeof bytes) != 0) return 20;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'B' || bytes[1] != '\n') return 21;
    if (read(0, bytes, sizeof bytes) != 1 || bytes[0] != 'A') return 22;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'C' || bytes[1] != '\n') return 23;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'x' || bytes[1] != '\n') return 24;
    if (read(0, bytes, sizeof bytes) != 0) return 25;
    if (read(0, bytes, sizeof bytes) != 2 || bytes[0] != 'y' || bytes[1] != '\n') return 26;
    if (read(0, bytes, sizeof bytes) != 0) return 27;
    if (read(0, bytes, 2) != 2 || (unsigned char)bytes[0] != 0xc3 || (unsigned char)bytes[1] != 0xa9) return 28;
    if (read(0, bytes, sizeof bytes) != 0) return 29;
    if (read(0, bytes, 1) != 1 || (unsigned char)bytes[0] != 0xc3) return 30;
    if (read(0, bytes, sizeof bytes) != 2 || (unsigned char)bytes[0] != 0xa9 || bytes[1] != '\n') return 31;
    return 0;
}
