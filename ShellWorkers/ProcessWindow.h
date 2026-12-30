#pragma once
#include <string.h>

typedef struct { unsigned columns, rows; } AShellProcessWindow;

// Use the guest's exported size for both indexed and native children.
// NativePane accepts positive dimensions up to 9999.
static inline AShellProcessWindow ashell_process_window(const char *const *env) {
    AShellProcessWindow size = {80, 24};
    for (; env && *env; env++) {
        const char *entry = *env;
        unsigned *field;
        if (!strncmp(entry, "COLUMNS=", 8)) { field = &size.columns; entry += 8; }
        else if (!strncmp(entry, "LINES=", 6)) { field = &size.rows; entry += 6; }
        else continue;
        unsigned value = 0;
        while (*entry >= '0' && *entry <= '9' && value <= 9999)
            value = value * 10 + (*entry++ - '0');
        if (!*entry && value && value <= 9999) *field = value;
    }
    return size;
}
