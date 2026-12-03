#ifndef ASHELL_PROCESS_DESCRIPTORS_H
#define ASHELL_PROCESS_DESCRIPTORS_H

#include <errno.h>
#include <fcntl.h>
#include <stddef.h>
#include <unistd.h>

// C ABI shared with the WasmKitCommand exact-grant entry point.
typedef struct {
    int fd;
    int slot;
    int flags;
} ashell_process_descriptor;

enum { ASHELL_PROCESS_DESCRIPTOR_LIMIT = 256 };

#endif
