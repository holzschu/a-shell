// Run on macOS with bash tests/process-api/scene-tty/check.sh.
#include "ios_system/ios_system.h"
#include "NativePane.h"
#include "ProcessWindow.h"
#include <assert.h>
#include <fcntl.h>
#include <sys/socket.h>
#include <termios.h>
#include <unistd.h>

FILE *thread_stdin, *thread_stdout, *thread_stderr;
static int context, redirected;
void *ios_getContext(void) { return &context + context; }
int ios_isatty(int fd) { return fd != redirected; }
int ios_storeInteractive(void) { return 0; }

extern uint64_t ashell_scene_wasm_ticket(void);
extern int ashell_scene_child_tty(uint64_t, int, int, int, struct termios *);
extern void *ashell_scene_claim_wasm_input(int);
extern void ashell_scene_release_wasm_input(void *);
extern int ashell_scene_wasm_tty(int, int, int, void *);
extern bool ashell_scene_wasm_keyboard_input(const void *, bool *);

int main(void) {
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
    int in = dup(input[0]), err = dup(output[1]);
    uint32_t attrs[ASHELL_TERMIOS_SIZE / 4];
    redirected = -1;
    void *token = ashell_scene_claim_wasm_input(input[0]);
    assert(token && !ashell_scene_claim_wasm_input(input[0]));
    assert(!ashell_scene_wasm_tty(in, AShellTTYGetAttributes, 0, attrs));
    assert(!ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs));
    assert(ashell_scene_wasm_tty(other[1], AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    uint64_t ticket = ashell_scene_wasm_ticket();
    struct termios child;
    assert(ticket && !ashell_scene_child_tty(ticket, in, AShellTTYGetAttributes, 0, &child));
    assert(child.c_lflag & ECHO);
    child.c_lflag &= ~ECHO;
    assert(!ashell_scene_child_tty(ticket, in, AShellTTYSetAttributes, TCSANOW, &child));
    bool mapReturn = false;
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), &mapReturn) && mapReturn);
    assert(ashell_scene_child_tty(ticket, other[1], AShellTTYGetAttributes, 0, &child) == -ENOTTY);
    assert(attrs[3] & ICANON);
    attrs[0] &= ~ICRNL;
    attrs[3] &= ~(ICANON | ECHO);
    assert(!ashell_scene_wasm_tty(in, AShellTTYSetAttributes, TCSANOW, attrs));
    assert(ashell_scene_wasm_keyboard_input(ios_getContext(), &mapReturn) && !mapReturn);
    context = 1;
    assert(!ashell_scene_wasm_keyboard_input(ios_getContext(), &mapReturn));
    assert(ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    context = 0;
    ashell_scene_release_wasm_input(token);
    assert(!ashell_scene_wasm_keyboard_input(ios_getContext(), &mapReturn));
    assert(ashell_scene_wasm_tty(in, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    redirected = output[1];
    token = ashell_scene_claim_wasm_input(input[0]);
    assert(ticket != ashell_scene_wasm_ticket());
    assert(ashell_scene_child_tty(ticket, in, AShellTTYGetAttributes, 0, &child) == -ENOTTY);
    assert(token && ashell_scene_wasm_tty(err, AShellTTYGetAttributes, 0, attrs) == -ENOTTY);
    ashell_scene_release_wasm_input(token);
    redirected = input[0];
    assert(!ashell_scene_claim_wasm_input(input[0]));
    puts("PASS scene input, stderr, redirection, mode, isolation and release");
}
