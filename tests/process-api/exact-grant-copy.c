#define _POSIX_C_SOURCE 200809L
#include "../../ShellWorkers/ProcessGrant.h"
#include <stdio.h>

int main(void) {
    int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
    int readable = open("/dev/null", O_RDONLY | O_CLOEXEC);
    if (directory < 0 || readable < 0) return 1;
    char label[] = "/workspace";
    ashell_process_grant_slot slots[] = {
        {{readable, 0, ASHELL_GRANT_ACCESS_EXPLICIT}, NULL},
        {{directory, 8, ASHELL_GRANT_DIRECTORY | FD_CLOEXEC}, label},
    };
    ashell_owned_process_grant owned;
    if (ashell_copy_exact_process_grant(slots, 2, readable, &owned) != ENOTDIR || owned.count || owned.cwd != -1) return 2;
    slots[0].descriptor.flags |= ASHELL_GRANT_WRITE;
    if (ashell_copy_exact_process_grant(slots, 2, directory, &owned) != EACCES || owned.count || owned.cwd != -1) return 3;
    slots[0].descriptor.flags = ASHELL_GRANT_READ;
    if (ashell_copy_exact_process_grant(slots, 2, directory, &owned) != EINVAL) return 4;
    slots[0].descriptor.flags = ASHELL_GRANT_ACCESS_EXPLICIT;
    if (ashell_copy_exact_process_grant(slots, 2, directory, &owned)) return 5;
    label[1] = 'X';
    if (owned.count != 2 || owned.slots[0].descriptor.slot != 0 || owned.slots[1].descriptor.slot != 8 ||
        owned.slots[0].descriptor.flags != ASHELL_GRANT_ACCESS_EXPLICIT || strcmp(owned.slots[1].label, "/workspace")) return 6;
    if (owned.cwd == directory || owned.cwd == owned.slots[1].descriptor.fd || fcntl(owned.cwd, F_GETFD) != FD_CLOEXEC ||
        fcntl(owned.slots[0].descriptor.fd, F_GETFD) != FD_CLOEXEC || fcntl(owned.slots[1].descriptor.fd, F_GETFD) != FD_CLOEXEC) return 7;
    ashell_close_process_grant(&owned);
    if (fcntl(readable, F_GETFD) != FD_CLOEXEC || fcntl(directory, F_GETFD) != FD_CLOEXEC) return 8;
    if (ashell_copy_exact_process_grant(NULL, 0, -1, &owned) || owned.count || owned.cwd != -1) return 9;
    ashell_close_process_grant(&owned);
    close(readable);
    close(directory);
    puts("exact-process-grant-ok");
    return 0;
}
