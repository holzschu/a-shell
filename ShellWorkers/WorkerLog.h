#ifndef ASHELL_WORKER_LOG_H
#define ASHELL_WORKER_LOG_H

#include <dispatch/dispatch.h>
#include <os/log.h>
#include <string.h>

// One unified-log channel for both sides of a worker pane; see docs/debugging-workers.md.
// Format paths, keys and command names with %{public}: on a device Console
// shows other dynamic strings as <private>. Directory bookmark, launch and pty
// failures use os_log_error, pane lifecycle and spawn results os_log_info,
// per-directory details os_log_debug. Debug messages are captured only while
// debug logging is enabled (Console, `log stream --level debug`); info messages
// stay in memory for a while.
static inline os_log_t ashell_worker_log(void) {
    static os_log_t log;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ log = os_log_create("AsheKube.a-Shell", "ShellWorkers"); });
    return log;
}

// The command's first word for "%{public}.*s", without the quotes and
// backslash that bypass aliases ('\dash' arrives for dash). An environment
// assignment can carry a secret, so it yields an empty name instead.
static inline const char *ashell_worker_command_name(const char *command, int *length) {
    *length = 0;
    if (!command) return "";
    while (*command == '\'' || *command == '"' || *command == '\\') command++;
    while (command[*length] && !strchr(" \t'\"", command[*length])) {
        if (command[*length] == '=') { *length = 0; break; }
        (*length)++;
    }
    return command;
}

#endif
