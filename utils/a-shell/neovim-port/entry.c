// Keep Neovim's exit paths and stdio within its native command invocation.
#include <errno.h>
#include <setjmp.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <sys/types.h>
#include <sys/un.h>
#include <unistd.h>
#include <TargetConditionals.h>
#include "port-entry.h"

extern int nvim_main(int argc, char **argv);
extern int ios_isatty(int);
extern void ios_startInteractive(void);
extern char *ios_getenv(const char *);

static jmp_buf exit_target;
static int exit_status;
static FILE **command_streams;
static char *runtime_path;
#if TARGET_OS_SIMULATOR
static char socket_directory[] = "/tmp/nvim.XXXXXX";
static int owns_socket_directory;
#endif

pid_t nvim_port_fork(void) { errno = ENOSYS; return -1; }
FILE *nvim_port_stream(int index) { return command_streams[index]; }
char *nvim_port_runtime(void) { return runtime_path; }

// Use the app's existing private tmp directory without Neovim's nested
// tempname() directories, which leave no room for the Unix socket basename.
char *nvim_port_socket_dir(const char *tempdir) {
    // Allow room for a separator, the default name, its PID/index, and NUL.
    const size_t limit = sizeof(((struct sockaddr_un *)0)->sun_path) - sizeof("/nvim.99999.999");
    if (tempdir && strlen(tempdir) <= limit) return NULL;
    const char *tmp = getenv("TMPDIR");
    if (tmp && tmp[0] == '/') {
        // /var is the shorter spelling of /private/var on Apple platforms.
        if (strncmp(tmp, "/private/var/", 13) == 0) tmp += 8;
        size_t len = strlen(tmp);
        while (len > 1 && tmp[len - 1] == '/') len--;
        if (len <= limit) return strndup(tmp, len);
    }
#if TARGET_OS_SIMULATOR
    // CoreSimulator adds a long host path before Containers/. Its /tmp
    // can hold a short, private directory; never put the socket in /tmp itself.
    if (!owns_socket_directory) {
        strcpy(socket_directory, "/tmp/nvim.XXXXXX");
        owns_socket_directory = mkdtemp(socket_directory) != NULL;
    }
    if (owns_socket_directory) return strdup(socket_directory);
#endif
    return NULL;
}
int nvim_port_isatty(int index) { return ios_isatty(index); }
void nvim_port_start_terminal(void) { ios_startInteractive(); }
int nvim_port_dimensions(int *width, int *height) {
    const char *columns = ios_getenv("COLUMNS");
    const char *lines = ios_getenv("LINES");
    if (columns == NULL || lines == NULL) return 0;
    *width = atoi(columns);
    *height = atoi(lines);
    return *width > 0 && *height > 0;
}

_Noreturn void nvim_port_exit(int status) {
    exit_status = status;
    longjmp(exit_target, 1);
}

__attribute__((visibility("default")))
int nvim_port_run(int argc, char **argv, FILE **streams, const char *runtime) {
    runtime_path = strdup(runtime);
    if (!runtime_path) return 1;
    command_streams = streams;
    int status;
    if (setjmp(exit_target) == 0) {
        status = nvim_main(argc, argv);
    } else {
        status = exit_status;
    }
#if TARGET_OS_SIMULATOR
    if (owns_socket_directory) {
        rmdir(socket_directory);
        owns_socket_directory = 0;
    }
#endif
    free(runtime_path);
    runtime_path = NULL;
    command_streams = NULL;
    return status;
}
