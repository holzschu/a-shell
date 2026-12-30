#include <fcntl.h>
#include <limits.h>
#include <dispatch/dispatch.h>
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
typedef struct KeyBlock {
    struct KeyBlock *next;
    size_t offset, count;
    unsigned char bytes[];
} KeyBlock;

typedef struct SceneTTY {
    const void *context;
    uint64_t ticket;
    int streams[3];
    TerminalAttributes attributes;
    unsigned char *pending;
    size_t pendingCount, pendingCapacity;
    int keyboard;
    dispatch_source_t writable;
    KeyBlock *first, *last;
    struct SceneTTY *next;
} SceneTTY;

static SceneTTY *sceneTerminals;
static uint64_t lastTicket;

static void scene_clear_line(SceneTTY *tty) {
    if (tty->pendingCount)
        memset_s(tty->pending, tty->pendingCapacity, 0, tty->pendingCount);
    tty->pendingCount = 0;
}

// A paste can cross the transition back to normal line editing while
// older writes are still queued. Keep the whole line until its delimiter.
static bool scene_append(SceneTTY *tty, unsigned char byte) {
    if (tty->pendingCount == tty->pendingCapacity) {
        if (tty->pendingCapacity > (SIZE_MAX - sizeof(KeyBlock)) / 2) return false;
        size_t capacity = tty->pendingCapacity ? tty->pendingCapacity * 2 : MAX_CANON;
        unsigned char *line = malloc(capacity);
        if (!line) return false;
        if (tty->pending) {
            memcpy(line, tty->pending, tty->pendingCount);
            memset_s(tty->pending, tty->pendingCapacity, 0, tty->pendingCount);
            free(tty->pending);
        }
        tty->pending = line;
        tty->pendingCapacity = capacity;
    }
    tty->pending[tty->pendingCount++] = byte;
    return true;
}

static void scene_pop(SceneTTY *tty) {
    KeyBlock *block = tty->first;
    tty->first = block->next;
    if (!tty->first) tty->last = NULL;
    memset_s(block->bytes, block->count, 0, block->count);
    free(block);
}

static void scene_stop_writing(SceneTTY *tty) {
    if (!tty->writable) return;
    dispatch_source_cancel(tty->writable);
#if !__has_feature(objc_arc)
    dispatch_release(tty->writable);
#endif
    tty->writable = NULL;
    while (tty->first) scene_pop(tty);
}

// Dispatch I/O changes O_NONBLOCK on every duplicate of the UI's writer.
// Observe readiness instead. Match the claim and the live source before
// touching its queue, since an event may arrive after release.
static void scene_drain(uint64_t ticket, int fd) {
    pthread_mutex_lock(&sceneInputLock);
    SceneTTY *tty = sceneTerminals;
    while (tty && tty->ticket != ticket) tty = tty->next;
    if (tty && tty->writable && dispatch_source_get_handle(tty->writable) == (uintptr_t)fd) {
        size_t available = dispatch_source_get_data(tty->writable);
        while (tty->first && available) {
            KeyBlock *block = tty->first;
            size_t count = block->count - block->offset;
            if (count > available) count = available;
            const unsigned char *bytes = block->bytes + block->offset;
            ssize_t n = send(fd, bytes, count, MSG_DONTWAIT);
            if (n < 0 && errno == ENOTSOCK) {
                // A compound command uses a pipe with a single keyboard writer.
                n = write(fd, bytes, count > PIPE_BUF ? PIPE_BUF : count);
            }
            if (n < 0 && (errno == EAGAIN || errno == EINTR)) break;
            if (n <= 0) { scene_stop_writing(tty); break; }
            available -= (size_t)n;
            block->offset += (size_t)n;
            if (block->offset == block->count) scene_pop(tty);
        }
        if (!tty->first) scene_stop_writing(tty);
    }
    pthread_mutex_unlock(&sceneInputLock);
}

static void scene_write(SceneTTY *tty, const void *bytes, size_t count) {
    if (tty->keyboard < 0 || !count) return;
    KeyBlock *block = malloc(sizeof(*block) + count);
    if (!block) return;
    if (!tty->writable) {
        int fd = fcntl(tty->keyboard, F_DUPFD_CLOEXEC, 3);
        if (fd < 0) { free(block); return; }
        uint64_t ticket = tty->ticket;
        tty->writable = dispatch_source_create(DISPATCH_SOURCE_TYPE_WRITE, fd, 0,
                                               dispatch_get_global_queue(0, 0));
        if (!tty->writable) { close(fd); free(block); return; }
        dispatch_source_set_event_handler(tty->writable, ^{ scene_drain(ticket, fd); });
        dispatch_source_set_cancel_handler(tty->writable, ^{ close(fd); });
        dispatch_activate(tty->writable);
    }
    block->next = NULL;
    block->offset = 0;
    block->count = count;
    memcpy(block->bytes, bytes, count);
    if (tty->last) tty->last->next = block;
    else tty->first = block;
    tty->last = block;
}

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
    tty->keyboard = -1;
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
    scene_stop_writing(tty);
    if (tty->keyboard >= 0) close(tty->keyboard);
    for (int i = 0; i < 3; i++) if (tty->streams[i] >= 0) close(tty->streams[i]);
    scene_clear_line(tty);
    free(tty->pending);
    free(tty);
}

static uint64_t scene_ticket(const void *context) {
    uint64_t ticket = 0;
    pthread_mutex_lock(&sceneInputLock);
    for (SceneTTY *tty = sceneTerminals; tty; tty = tty->next)
        if (tty->context == context) { ticket = tty->ticket; break; }
    pthread_mutex_unlock(&sceneInputLock);
    return ticket;
}

uint64_t ashell_scene_wasm_ticket(void) {
    return scene_ticket(ios_getContext());
}

bool ashell_scene_owns_wasm_ticket(const void *context, uint64_t ticket) {
    return context && ticket && scene_ticket(context) == ticket;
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
        else {
            memcpy(&tty->attributes, wire, sizeof(tty->attributes));
            if (value == TCSAFLUSH) scene_stop_writing(tty);
            if (tty->pendingCount && (value == TCSAFLUSH || !(tty->attributes.lflag & ICANON))) {
                if (value != TCSAFLUSH) scene_write(tty, tty->pending, tty->pendingCount);
                scene_clear_line(tty);
            }
        }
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

// Deliver hidden canonical input as a line. The UI must never echo it or
// add it to history, even when a child Worker is reading the terminal.
bool ashell_scene_wasm_keyboard_input(const void *context, int writer, const void *input, size_t count, bool *echo) {
    *echo = true;
    const unsigned char *bytes = input;
    uint64_t ticket = 0;
    while (count) {
        pthread_mutex_lock(&sceneInputLock);
        SceneTTY *tty = sceneTerminals;
        while (tty && tty->context != context) tty = tty->next;
        if (!tty || (ticket && tty->ticket != ticket) ||
            (!ticket && !tty->pendingCount && !tty->first && (tty->attributes.lflag & (ICANON | ECHO)) == (ICANON | ECHO))) {
            pthread_mutex_unlock(&sceneInputLock);
            return ticket != 0;
        }
        ticket = tty->ticket;
        if (tty->keyboard < 0) tty->keyboard = fcntl(writer, F_DUPFD_CLOEXEC, 3);
        TerminalAttributes t = tty->attributes;
        // Let the view echo only this event, never previously hidden bytes.
        if (!(t.lflag & ECHO)) *echo = false;
        unsigned char line[MAX_CANON + 1];
        size_t used = 0;
        while (count && used < sizeof line) {
            unsigned char ch = *bytes++;
            count--;
            if (ch == '\r' && (t.iflag & IGNCR)) continue;
            if (ch == '\r' && (t.iflag & ICRNL)) ch = '\n';
            if (!(t.lflag & ICANON)) {
                line[used++] = ch;
            } else if (ch == '\n' || (t.cc[VEOF] != _POSIX_VDISABLE && ch == t.cc[VEOF])) {
                if (scene_append(tty, ch)) scene_write(tty, tty->pending, tty->pendingCount);
                scene_clear_line(tty);
                break;
            } else if (ch == t.cc[VERASE] && ch != _POSIX_VDISABLE) {
                if (tty->pendingCount) tty->pending[--tty->pendingCount] = 0;
            } else if (ch == t.cc[VKILL] && ch != _POSIX_VDISABLE) {
                scene_clear_line(tty);
            } else if (!scene_append(tty, ch)) {
                scene_clear_line(tty);
                count = 0;
                break;
            }
        }
        scene_write(tty, line, used);
        pthread_mutex_unlock(&sceneInputLock);
        memset_s(line, sizeof line, 0, sizeof line);
    }
    return true;
}

ssize_t ashell_scene_command_terminal_read(int fd,
        void *buffer, size_t count) {
    if (!ashell_scene_is_command_input(ios_getContext(), fd) || ios_storeInteractive()) return -2;
    TerminalAttributes t;
    if (ashell_scene_wasm_tty(fd, AShellTTYGetAttributes, 0, &t))
        return ashell_canonical_socket_read(fd, buffer, count, 4);
    if (!(t.lflag & ICANON)) return -2;
    return ashell_canonical_socket_read(fd, buffer, count, t.cc[VEOF]);
}
