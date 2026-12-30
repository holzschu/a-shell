// Run on macOS with bash tests/process-api/scene-tty/check.sh.
#include "ios_system/ios_system.h"
#include "NativePane.h"
#include "ProcessWindow.h"
#include <assert.h>
#include <fcntl.h>
#include <limits.h>
#include <signal.h>
#include <stdlib.h>
#include <string.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>

FILE *thread_stdin, *thread_stdout, *thread_stderr;
static int context, redirected;
void *ios_getContext(void) { return &context + context; }
int ios_isatty(int fd) { return fd != redirected; }
int ios_storeInteractive(void) { return 0; }

extern uint64_t ashell_scene_wasm_ticket(void);
extern bool ashell_scene_owns_wasm_ticket(const void *, uint64_t);
extern int ashell_scene_child_tty(uint64_t, int, int, int, struct termios *);
extern void *ashell_scene_claim_wasm_input(int);
extern void ashell_scene_release_wasm_input(void *);
extern int ashell_scene_wasm_tty(int, int, int, void *);
extern bool ashell_scene_wasm_keyboard_input(const void *context, int writer, const void *input, size_t count, bool *echo);

int main(void) {
    alarm(10);
    const char *env[] = {"TERM=xterm", "COLUMNS=119", "LINES=47", NULL};
    AShellProcessWindow size = ashell_process_window(env);
    assert(size.columns == 119 && size.rows == 47);
    const char *invalid[] = {"COLUMNS=10000", "LINES=-1", NULL};
    size = ashell_process_window(invalid);
    assert(size.columns == 80 && size.rows == 24);
    int input[2], output[2], other[2];
    assert(socketpair(AF_UNIX, SOCK_STREAM, 0, input) == 0);
    assert(pipe(output) == 0 && pipe(other) == 0);
    thread_stdin = fdopen(input[0], "r");
    thread_stdout = thread_stderr = fdopen(output[1], "w");
    int keyboardFlags = fcntl(input[1], F_GETFL);
    int in = dup(input[0]), err = dup(output[1]);
    uint32_t attrs[ASHELL_TERMIOS_SIZE / 4];
    redirected = -1;
    void *token = ashell_scene_claim_wasm_input(input[0]);
    assert(token && !ashell_scene_claim_wasm_input(input[0]));
    assert(!ashell_scene_wasm_tty(in, AShellTTYGetAttributes, 0, attrs));
    assert(!ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs));
    assert(ashell_scene_wasm_tty(other[1], AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    uint64_t ticket = ashell_scene_wasm_ticket();
    assert(ashell_scene_owns_wasm_ticket(ios_getContext(), ticket));
    assert(!ashell_scene_owns_wasm_ticket(&context + 1, ticket));
    assert(!ashell_scene_owns_wasm_ticket(ios_getContext(), 0));
    struct termios child;
    assert(ticket && !ashell_scene_child_tty(ticket, in, AShellTTYGetAttributes, 0, &child));
    assert(child.c_lflag & ECHO);
    child.c_lflag &= ~ECHO;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSANOW, &child));
    char received[16];
    bool echo = false;
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "abX\177", 4, &echo));
    assert(recv(input[0], received, sizeof(received), MSG_DONTWAIT) < 0 && errno == EAGAIN);
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "c\r", 2, &echo));
    assert(!echo);
    assert(recv(input[0], received, 4, MSG_WAITALL) == 4);
    assert(!memcmp(received, "abc\n", 4));
    assert(ashell_scene_child_tty(ticket, other[1], AShellTTYGetAttributes, 0, &child) == -ENOTTY);
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "held", 4, &echo));
    child.c_lflag |= ECHO;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSADRAIN, &child));
    child.c_lflag &= ~ICANON;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSANOW, &child));
    assert(recv(input[0], received, 4, MSG_WAITALL) == 4 && !memcmp(received, "held", 4));
    int flags = fcntl(output[1], F_GETFL);
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "z", 1, &echo));
    assert(echo);
    assert(fcntl(output[1], F_GETFL) == flags);
    assert(recv(input[0], received, 1, MSG_WAITALL) == 1 && received[0] == 'z');
    child.c_lflag = (child.c_lflag | ICANON) & ~ECHO;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSANOW, &child));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "a", 1, &echo));
    child.c_lflag |= ECHO;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSANOW, &child));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "b\ncd\n", 5, &echo));
    assert(recv(input[0], received, 6, MSG_WAITALL) == 6 && !memcmp(received, "ab\ncd\n", 6));
    assert(attrs[3] & ICANON);
    attrs[0] &= ~ICRNL;
    attrs[3] &= ~(ICANON | ECHO);
    assert(!ashell_scene_wasm_tty(in, AShellTTYSetAttributes, TCSANOW, attrs));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "\r", 1, &echo));
    assert(recv(input[0], received, 1, MSG_WAITALL) == 1 && received[0] == '\r');
    // A paste larger than the socket must return before the guest starts reading.
    int capacity = 32768;
    assert(!setsockopt(input[1], SOL_SOCKET, SO_SNDBUF, &capacity, sizeof capacity));
    assert(!setsockopt(input[0], SOL_SOCKET, SO_RCVBUF, &capacity, sizeof capacity));
    size_t length = 512 * 1024;
    char *paste = malloc(length);
    assert(paste);
    memset(paste, 'x', length);
    paste[length - 1] = 'y';
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], paste, length, &echo));
    // Return to normal editing while the first paste still fills the socket.
    attrs[3] |= ICANON | ECHO;
    assert(!ashell_scene_wasm_tty(in, AShellTTYSetAttributes, TCSANOW, attrs));
    bool held = ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "after\n", 6, &echo);
    fprintf(stderr, "keyboard flags preserved=%d next event queued=%d\n",
            fcntl(input[1], F_GETFL) == keyboardFlags, held);
    assert(held && echo);
    char longLine[MAX_CANON * 2 + 1];
    memset(longLine, 'q', sizeof longLine);
    longLine[sizeof longLine - 1] = '\n';
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], longLine, sizeof longLine, &echo));
    assert(fcntl(input[1], F_GETFL) == keyboardFlags);
    memset(paste, 0, length);
    assert(recv(input[0], paste, length, MSG_WAITALL) == (ssize_t)length);
    assert(paste[0] == 'x' && paste[length - 1] == 'y');
    assert(recv(input[0], received, 6, MSG_WAITALL) == 6 && !memcmp(received, "after\n", 6));
    assert(fcntl(input[1], F_GETFL) == keyboardFlags);
    char line[sizeof longLine];
    size_t used = 0;
    do {
        ssize_t n = recv(input[0], line + used, sizeof line - used, 0);
        assert(n > 0);
        used += (size_t)n;
    } while (line[used - 1] != '\n');
    assert(used == sizeof longLine && !memcmp(line, longLine, used));
    // Flush an oversized paste before reading. Bytes already accepted by
    // the socket may arrive, but the queued tail must not precede the next key.
    attrs[3] &= ~(ICANON | ECHO);
    assert(!ashell_scene_wasm_tty(in, AShellTTYSetAttributes, TCSANOW, attrs));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], paste, length, &echo));
    assert(!ashell_scene_wasm_tty(in, AShellTTYSetAttributes, TCSAFLUSH, attrs));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "z", 1, &echo));
    for (;;) {
        ssize_t n = recv(input[0], paste, length, 0);
        assert(n > 0);
        assert(!memchr(paste, 'y', (size_t)n));
        if (paste[n - 1] == 'z') break;
    }
    free(paste);
    context = 1;
    assert(!ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "x", 1, &echo));
    assert(ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    context = 0;
    ashell_scene_release_wasm_input(token);
    assert(!ashell_scene_wasm_keyboard_input(ios_getContext(), input[1], "x", 1, &echo));
    assert(ashell_scene_wasm_tty(in, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    redirected = output[1];
    token = ashell_scene_claim_wasm_input(input[0]);
    assert(ticket != ashell_scene_wasm_ticket());
    assert(!ashell_scene_owns_wasm_ticket(ios_getContext(), ticket));
    assert(ashell_scene_child_tty(ticket, in, AShellTTYGetAttributes, 0, &child) == -ENOTTY);
    assert(token && ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    ashell_scene_release_wasm_input(token);
    redirected = input[0];
    assert(!ashell_scene_claim_wasm_input(input[0]));
    puts("PASS scene input, stderr, redirection, mode, isolation and release");
}
