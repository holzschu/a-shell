#ifndef ASHELL_WORKER_LOG_H
#define ASHELL_WORKER_LOG_H

#include <dispatch/dispatch.h>
#include <os/log.h>

// One unified-log channel for both sides of a worker pane; see docs/debugging-workers.md.
// Format paths, keys and command names with %{public}: on a device Console
// shows other dynamic strings as <private>. Failures use os_log_error, pane
// lifecycle os_log_info and per-directory details os_log_debug, so nothing
// below the default level is stored until Console or `log` asks for it.
static inline os_log_t ashell_worker_log(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("AsheKube.a-Shell", "ShellWorkers"); });
    return log;
}

// Length of the command's first word for "%{public}.*s". An environment
// assignment can carry a secret, so it logs as an empty name instead.
static inline int ashell_worker_command_name_length(const char *command) {
    int length = 0;
    while (command && command[length] && command[length] != ' ' && command[length] != '\t') {
        if (command[length] == '=') return 0;
        length++;
    }
    return length;
}

#endif
