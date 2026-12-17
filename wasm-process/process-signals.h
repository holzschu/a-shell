#ifndef ASHELL_PROCESS_SIGNALS_H
#define ASHELL_PROCESS_SIGNALS_H

#include <stdint.h>
#include <__typedef_sigset_t.h>

// Optional: process.c links without the guest signal layer. signals.c can
// also link alone for programs that only need a guest-local alarm.
typedef int32_t (*ashell_wait_function)(int32_t, uint32_t, int32_t *);
__attribute__((weak)) void ashell_signal_watch_child(int32_t, int32_t, ashell_wait_function);
__attribute__((weak)) void ashell_signal_watch_fork(void);
__attribute__((weak)) int ashell_signal_raise_if_handled(int);
// Return whether the current state needs an override of the broker's inherited state.
__attribute__((weak)) int ashell_spawn_signals(sigset_t *mask, sigset_t *ignored);

// Publish neither set unless the host returned all eight 16-bit words.
static inline int ashell_read_spawn_signals(int (*read_word)(int), sigset_t *mask, sigset_t *ignored) {
    if (!read_word) return 0;
    sigset_t sets[2] = {0};
    for (int word = 0; word < 8; word++) {
        int bits = read_word(word);
        if (bits < 0 || bits > UINT16_MAX) return 0;
        sets[word / 4] |= (sigset_t)bits << (16 * (word % 4));
    }
    *mask = sets[0];
    *ignored = sets[1];
    return 1;
}

#endif
