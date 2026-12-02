#pragma once

#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>

// The caller must already have established that fd is the input socket of
// the live command terminal in canonical mode. The socket stays open on VEOF.
static inline ssize_t ashell_canonical_socket_read(int fd, void *buffer, size_t count, unsigned char eof) {
    if (!count || eof == _POSIX_VDISABLE) return read(fd, buffer, count);
    unsigned char *bytes = buffer;
    size_t received = 0;
    while (received < count) {
        // Do not peek and then bulk-read: another reader may move the boundary.
        unsigned char byte;
        ssize_t n = recv(fd, &byte, 1, received ? MSG_DONTWAIT : 0);
        if (n <= 0) return received ? (ssize_t)received : n;
        if (byte == eof) return (ssize_t)received;
        bytes[received++] = byte;
        if (byte == '\n') break;
    }
    return (ssize_t)received;
}
