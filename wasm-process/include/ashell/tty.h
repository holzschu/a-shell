#ifndef ASHELL_GUEST_TTY_H
#define ASHELL_GUEST_TTY_H

#include <stdint.h>

#ifdef __cplusplus
extern "C" {
#endif

enum { ASHELL_TTY_GETATTR, ASHELL_TTY_SETATTR, ASHELL_TTY_GETPGRP, ASHELL_TTY_SETPGRP };
struct termios;

// Resolve fd in the guest descriptor table. attrs points to the 44-byte
// termios wire record for GETATTR/SETATTR only. Errors are negative WASI errno.
#if defined(__wasm32__)
__attribute__((import_module("ashell_v1"), import_name("process_tty")))
#endif
int32_t ashell_process_tty(int32_t operation, int32_t fd, int32_t value, struct termios *attrs);

#ifdef __cplusplus
}
#endif

#endif
