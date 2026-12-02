// Compile the same native runner in the app under a distinct public ABI.
#define ASHELL_HOST_PANE 1
#define ashell_pane_spawn ashell_host_pane_spawn
#define ashell_pane_spawn_ex ashell_host_pane_spawn_ex
#define ashell_pane_poll ashell_host_pane_poll
#define ashell_pane_poll_usage ashell_host_pane_poll_usage
#define ashell_pane_resize ashell_host_pane_resize
#define ashell_pane_close_stdin ashell_host_pane_close_stdin
#define ashell_pane_interrupt ashell_host_pane_interrupt
#define ashell_pane_cancel ashell_host_pane_cancel
#define ashell_pane_release ashell_host_pane_release
#include "NativePane.m"

typedef struct SceneCommandInput {
    const void *context;
    int descriptor;
    struct SceneCommandInput *next;
} SceneCommandInput;

static pthread_mutex_t sceneInputLock = PTHREAD_MUTEX_INITIALIZER;
static SceneCommandInput *sceneInputs;

void *ashell_scene_register_command_input(int fd) {
    const void *context = ios_getContext();
    if (!context) return NULL;
    SceneCommandInput *entry = calloc(1, sizeof(*entry));
    if (!entry) return NULL;
    entry->descriptor = fcntl(fd, F_DUPFD_CLOEXEC, 0);
    if (entry->descriptor < 0) { free(entry); return NULL; }
    entry->context = context;
    pthread_mutex_lock(&sceneInputLock);
    entry->next = sceneInputs;
    sceneInputs = entry;
    pthread_mutex_unlock(&sceneInputLock);
    return entry;
}

void ashell_scene_unregister_command_input(void *token) {
    if (!token) return;
    pthread_mutex_lock(&sceneInputLock);
    SceneCommandInput **next = &sceneInputs;
    while (*next && *next != token) next = &(*next)->next;
    SceneCommandInput *entry = *next;
    if (entry) *next = entry->next;
    pthread_mutex_unlock(&sceneInputLock);
    if (entry) { close(entry->descriptor); free(entry); }
}

bool ashell_scene_is_command_input(const void *context, int fd) {
    struct stat candidate;
    if (!context || fstat(fd, &candidate) || !S_ISSOCK(candidate.st_mode) || !candidate.st_ino) return false;
    bool matches = false;
    pthread_mutex_lock(&sceneInputLock);
    for (SceneCommandInput *entry = sceneInputs; entry; entry = entry->next) {
        struct stat live;
        if (entry->context == context && fstat(entry->descriptor, &live) == 0 &&
            S_ISSOCK(live.st_mode) && live.st_dev == candidate.st_dev && live.st_ino == candidate.st_ino) {
            matches = true;
            break;
        }
    }
    pthread_mutex_unlock(&sceneInputLock);
    return matches;
}

ssize_t ashell_scene_command_terminal_read(int fd,
        void *buffer, size_t count) {
    if (!ashell_scene_is_command_input(ios_getContext(), fd) || ios_storeInteractive()) return -2;
    return ashell_canonical_socket_read(fd, buffer, count, 4);
}
