#ifndef ASHELL_TERMIOS_H
#define ASHELL_TERMIOS_H

#include <stdint.h>
#include <sys/types.h>

#ifdef __cplusplus
extern "C" {
#endif

/* a-Shell's fixed-width, little-endian Darwin terminal ABI. */
typedef uint32_t tcflag_t;
typedef uint32_t speed_t;
typedef unsigned char cc_t;

#define NCCS 20
#define VEOF 0
#define VEOL 1
#define VERASE 3
#define VKILL 5
#define VINTR 8
#define VQUIT 9
#define VSUSP 10
#define VSTART 12
#define VSTOP 13
#define VMIN 16
#define VTIME 17

#define IGNBRK 0x0001u
#define BRKINT 0x0002u
#define IGNPAR 0x0004u
#define PARMRK 0x0008u
#define INPCK 0x0010u
#define ISTRIP 0x0020u
#define INLCR 0x0040u
#define IGNCR 0x0080u
#define ICRNL 0x0100u
#define IXON 0x0200u
#define IXOFF 0x0400u
#define IXANY 0x0800u
#define OPOST 0x0001u
#define ONLCR 0x0002u
#define CSIZE 0x0300u
#define CS5 0x0000u
#define CS6 0x0100u
#define CS7 0x0200u
#define CS8 0x0300u
#define CSTOPB 0x0400u
#define CREAD 0x0800u
#define PARENB 0x1000u
#define PARODD 0x2000u
#define HUPCL 0x4000u
#define CLOCAL 0x8000u
#define ECHOE 0x00000002u
#define ECHOK 0x00000004u
#define ECHO 0x00000008u
#define ECHONL 0x00000010u
#define ISIG 0x00000080u
#define ICANON 0x00000100u
#define IEXTEN 0x00000400u
#define TOSTOP 0x00400000u
#define NOFLSH 0x80000000u

/* Baud rates are the numeric values carried by the wire fields. */
#define B0 0u
#define B50 50u
#define B75 75u
#define B110 110u
#define B134 134u
#define B150 150u
#define B200 200u
#define B300 300u
#define B600 600u
#define B1200 1200u
#define B1800 1800u
#define B2400 2400u
#define B4800 4800u
#define B7200 7200u
#define B9600 9600u
#define B14400 14400u
#define B19200 19200u
#define B28800 28800u
#define B38400 38400u
#define B57600 57600u
#define B76800 76800u
#define B115200 115200u
#define B230400 230400u

#define TCSANOW 0
#define TCSADRAIN 1
#define TCSAFLUSH 2

#define TCIFLUSH 1
#define TCOFLUSH 2
#define TCIOFLUSH 3
#define TCOOFF 1
#define TCOON 2
#define TCIOFF 3
#define TCION 4

struct termios {
    tcflag_t c_iflag, c_oflag, c_cflag, c_lflag;
    cc_t c_cc[NCCS];
    speed_t c_ispeed, c_ospeed;
};

speed_t cfgetispeed(const struct termios *);
speed_t cfgetospeed(const struct termios *);
int cfsetispeed(struct termios *, speed_t);
int cfsetospeed(struct termios *, speed_t);
int tcgetattr(int, struct termios *);
int tcsetattr(int, int, const struct termios *);
int tcflush(int, int);
int tcdrain(int);
int tcflow(int, int);
int tcsendbreak(int, int);
pid_t tcgetpgrp(int);
int tcsetpgrp(int, pid_t);

#ifdef __cplusplus
}
#endif

#endif
