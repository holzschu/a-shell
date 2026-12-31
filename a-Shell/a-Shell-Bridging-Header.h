//
//  Use this file to import your target's public headers that you would like to expose to Swift.
//

#import "KBWebViewBase.h"
#import "../ShellWorkers/PaneWire.h"
#include "../ShellWorkers/NativePane.h"
#include <errno.h>
#include <sys/types.h>

#if __has_include(<ios_system/ios_spawn.h>)
#include <ios_system/ios_spawn.h>
#endif

// Older ios_system builds do not have the worker-only POSIX adapter.
static inline int ashellSpawnWorkerWithDirectory(pid_t *pid, const char *path, const char *directory,
                                                  char *const argv[], char *const envp[]) {
#if defined(IOS_SPAWN_H)
    ios_posix_spawn_file_actions_t actions;
    int error = ios_posix_spawn_file_actions_init(&actions);
    if (error) return error;
    error = ios_posix_spawn_file_actions_addchdir_np(&actions, directory);
    if (!error) error = ios_posix_spawn(pid, path, &actions, NULL, argv, envp);
    ios_posix_spawn_file_actions_destroy(&actions);
    return error;
#else
    return ENOTSUP;
#endif
}

static inline pid_t ashellWaitWorker(pid_t pid, int *status, int options) {
#if defined(IOS_SPAWN_H)
    return ios_wait4(pid, status, options, NULL, NULL);
#else
    errno = ENOTSUP;
    return -1;
#endif
}
#import "../ShellWorkers/WorkerLog.h"

// Existing ios_system status setter; pthread cancellation skips a command return.
void set_session_errno(int status);

// ios_system's argv-based shell dispatch and per-process exit status.
int ios_execv(const char *path, char *const argv[]);
int ios_pidStatus(pid_t pid);

int codex_ios_export_default_home(void);

bool ashell_scene_owns_wasm_ticket(const void *context, uint64_t ticket);
bool ashell_scene_wasm_keyboard_input(const void *context, int writer, const void *input, size_t count, bool *echo);
void *ashell_scene_register_command_input(int fd);
void ashell_scene_unregister_command_input(void *token);
ssize_t ashell_scene_command_terminal_read(int fd, void *buffer, size_t count);
