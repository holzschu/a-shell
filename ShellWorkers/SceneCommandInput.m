#include <fcntl.h>
#include <pthread.h>
#include <stdbool.h>
#include <stdlib.h>
#include <sys/stat.h>
#import "ios_system/ios_system.h"
#include "TerminalRead.h"
#include "TerminalAttributes.h"
#include <string.h>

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

// WasmKit borrows duplicates of the guest descriptors. Keep the original
// streams alive for the claim, so closing and reusing a slot cannot grant it
// terminal access. Redirected streams never enter the claim.
typedef struct SceneTTY {
    const void *context;
    uint64_t ticket;
    int streams[3];
    TerminalAttributes attributes;
    struct SceneTTY *next;
} SceneTTY;

static SceneTTY *sceneTerminals;
static uint64_t lastTicket;

static bool same_stream(int fd, int held) {
    struct stat a, b;
    return held >= 0 && !fstat(fd, &a) && !fstat(held, &b) &&
        (S_ISSOCK(a.st_mode) || S_ISFIFO(a.st_mode)) &&
        (a.st_mode & S_IFMT) == (b.st_mode & S_IFMT) &&
        a.st_ino && a.st_ino == b.st_ino && a.st_dev == b.st_dev;
}

__attribute__((used, visibility("default")))
void *ashell_scene_claim_wasm_input(int fd) {
    const void *context = ios_getContext();
    if (!context || !thread_stdin || fd != fileno(thread_stdin) || !ios_isatty(fd) || !same_stream(fd, fd)) return NULL;
    SceneTTY *tty = calloc(1, sizeof(*tty));
    if (!tty) return NULL;
    tty->context = context;
    FILE *streams[] = {thread_stdin, thread_stdout, thread_stderr};
    for (int i = 0; i < 3; i++) {
        int stream = streams[i] ? fileno(streams[i]) : -1;
        tty->streams[i] = stream >= 0 && ios_isatty(stream) ? fcntl(stream, F_DUPFD_CLOEXEC, 3) : -1;
    }
    tty->attributes = (TerminalAttributes){
        .iflag = ICRNL | IXON, .oflag = OPOST | ONLCR, .cflag = CS8 | CREAD,
        .lflag = ICANON | ECHO | ISIG | IEXTEN, .ispeed = B38400, .ospeed = B38400,
        .cc = {[VINTR] = 3, [VQUIT] = 28, [VERASE] = 127, [VKILL] = 21,
               [VEOF] = 4, [VSUSP] = 26, [VSTART] = 17, [VSTOP] = 19, [VMIN] = 1},
    };
    pthread_mutex_lock(&sceneInputLock);
    SceneTTY *entry = sceneTerminals;
    while (entry && entry->context != context) entry = entry->next;
    if (!entry && tty->streams[0] >= 0 && lastTicket != UINT64_MAX) {
        tty->ticket = ++lastTicket;
        tty->next = sceneTerminals;
        sceneTerminals = tty;
        pthread_mutex_unlock(&sceneInputLock);
        return tty;
    }
    pthread_mutex_unlock(&sceneInputLock);
    for (int i = 0; i < 3; i++) if (tty->streams[i] >= 0) close(tty->streams[i]);
    free(tty);
    return NULL;
}

__attribute__((used, visibility("default")))
void ashell_scene_release_wasm_input(void *token) {
    pthread_mutex_lock(&sceneInputLock);
    SceneTTY **next = &sceneTerminals;
    while (*next && *next != token) next = &(*next)->next;
    SceneTTY *tty = *next;
    if (tty) *next = tty->next;
    pthread_mutex_unlock(&sceneInputLock);
    if (!tty) return;
    for (int i = 0; i < 3; i++) if (tty->streams[i] >= 0) close(tty->streams[i]);
    free(tty);
}

uint64_t ashell_scene_wasm_ticket(void) {
    const void *context = ios_getContext();
    uint64_t ticket = 0;
    pthread_mutex_lock(&sceneInputLock);
    for (SceneTTY *tty = sceneTerminals; tty; tty = tty->next)
        if (tty->context == context) { ticket = tty->ticket; break; }
    pthread_mutex_unlock(&sceneInputLock);
    return ticket;
}

// The broker supplies the ticket from the parent, never from a guest.
// An inherited descriptor must still identify one of that claim's streams.
static int scene_tty(uint64_t ticket, int fd, int operation, int value, void *wire) {
    if (!ticket) return -ENOTTY;
    int status = -ENOTTY;
    pthread_mutex_lock(&sceneInputLock);
    for (SceneTTY *tty = sceneTerminals; tty; tty = tty->next) {
        if (tty->ticket != ticket || !(same_stream(fd, tty->streams[0]) ||
            same_stream(fd, tty->streams[1]) || same_stream(fd, tty->streams[2]))) continue;
        status = 0;
        if (operation == AShellTTYGetGroup || operation == AShellTTYSetGroup) break;
        if (!wire) status = -EFAULT;
        else if (operation == AShellTTYGetAttributes) memcpy(wire, &tty->attributes, sizeof(tty->attributes));
        else if (operation != AShellTTYSetAttributes ||
                 (value != TCSANOW && value != TCSADRAIN && value != TCSAFLUSH)) status = -EINVAL;
        else memcpy(&tty->attributes, wire, sizeof(tty->attributes));
        break;
    }
    pthread_mutex_unlock(&sceneInputLock);
    return status;
}

int ashell_scene_wasm_tty(int fd, int operation, int value, void *wire) {
    return scene_tty(ashell_scene_wasm_ticket(), fd, operation, value, wire);
}

int ashell_scene_child_tty(uint64_t ticket, int fd, int operation, int value, struct termios *native) {
    TerminalAttributes wire;
    if (operation == AShellTTYSetAttributes) ashell_termios_encode(native, &wire);
    int status = scene_tty(ticket, fd, operation, value, &wire);
    if (!status && operation == AShellTTYGetAttributes) return ashell_termios_decode(&wire, native);
    return status;
}

static bool direct_input(const void *context, int fd, bool *mapReturn) {
    bool direct = false;
    pthread_mutex_lock(&sceneInputLock);
    for (SceneTTY *tty = sceneTerminals; tty; tty = tty->next) {
        if (tty->context != context || (fd >= 0 && !same_stream(fd, tty->streams[0]))) continue;
        if (mapReturn) *mapReturn = (tty->attributes.iflag & (ICRNL | IGNCR)) == ICRNL;
        direct = (tty->attributes.lflag & (ICANON | ECHO)) != (ICANON | ECHO);
        break;
    }
    pthread_mutex_unlock(&sceneInputLock);
    return direct;
}

// The keyboard belongs to the scene. The command can close its FILE on
// another thread, so never dereference that stream from the UI.
bool ashell_scene_wasm_keyboard_input(const void *context, bool *mapReturn) {
    return direct_input(context, -1, mapReturn);
}

ssize_t ashell_scene_command_terminal_read(int fd,
        void *buffer, size_t count) {
    if (!ashell_scene_is_command_input(ios_getContext(), fd) || direct_input(ios_getContext(), fd, NULL) || ios_storeInteractive()) return -2;
    return ashell_canonical_socket_read(fd, buffer, count, 4);
}
