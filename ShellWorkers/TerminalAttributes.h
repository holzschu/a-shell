#ifndef ASHELL_TERMINAL_ATTRIBUTES_H
#define ASHELL_TERMINAL_ATTRIBUTES_H

#include <errno.h>
#include <stdint.h>
#include <string.h>
#include <termios.h>
#include "NativePane.h"

// Native Darwin termios contains machine-width fields; the guest wire does not.
typedef struct {
    uint32_t iflag, oflag, cflag, lflag;
    uint8_t cc[20];
    uint32_t ispeed, ospeed;
} TerminalAttributes;
_Static_assert(sizeof(TerminalAttributes) == ASHELL_TERMIOS_SIZE && NCCS == 20, "termios wire layout");

static inline void ashell_termios_encode(const struct termios *native, void *wire) {
    TerminalAttributes result = {
        .iflag = native->c_iflag, .oflag = native->c_oflag,
        .cflag = native->c_cflag, .lflag = native->c_lflag,
        .ispeed = cfgetispeed(native), .ospeed = cfgetospeed(native),
    };
    memcpy(result.cc, native->c_cc, sizeof(result.cc));
    memcpy(wire, &result, sizeof(result));
}

static inline int ashell_termios_decode(const void *wire, struct termios *native) {
    TerminalAttributes input;
    memcpy(&input, wire, sizeof(input));
    native->c_iflag = input.iflag;
    native->c_oflag = input.oflag;
    native->c_cflag = input.cflag;
    native->c_lflag = input.lflag;
    memcpy(native->c_cc, input.cc, sizeof(input.cc));
    if (cfsetispeed(native, input.ispeed) || cfsetospeed(native, input.ospeed)) return -errno;
    return 0;
}

#endif
