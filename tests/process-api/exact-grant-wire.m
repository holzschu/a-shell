#import "../../ShellWorkers/ProcessGrantWire.h"
#include <stdio.h>

int main(void) {
    @autoreleasepool {
        int directory = open(".", O_RDONLY | O_DIRECTORY | O_CLOEXEC);
        int readable = open("/dev/null", O_RDONLY | O_CLOEXEC);
        if (directory < 0 || readable < 0) return 1;
        const ashell_process_grant_slot sources[] = {
            {{readable, 0, ASHELL_GRANT_ACCESS_EXPLICIT}, NULL},
            {{directory, 8, ASHELL_GRANT_DIRECTORY | FD_CLOEXEC}, "/workspace"},
        };
        NSData *metadata;
        NSArray<NSFileHandle *> *handles;
        if (ashell_encode_exact_process_grant(sources, 2, directory, &metadata, &handles)) return 2;
        close(directory);
        close(readable);
        ashell_process_grant_slot decoded[ASHELL_PROCESS_DESCRIPTOR_LIMIT];
        size_t count;
        int cwd;
        if (ashell_decode_exact_process_grant(metadata, handles, decoded, &count, &cwd)) return 3;
        if (count != 2 || decoded[0].descriptor.slot != 0 || decoded[1].descriptor.slot != 8 ||
            decoded[0].descriptor.flags != ASHELL_GRANT_ACCESS_EXPLICIT || strcmp(decoded[1].label, "/workspace") ||
            cwd < 0 || cwd == decoded[1].descriptor.fd) return 4;
        ashell_owned_process_grant received;
        if (ashell_copy_exact_process_grant(decoded, count, cwd, &received)) return 5;
        ashell_close_process_grant(&received);
        NSMutableData *malformed = [metadata mutableCopy];
        const unsigned char unexpected = 2;
        [malformed appendBytes:&unexpected length:1];
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EINVAL || count || cwd != -1) return 6;
        malformed.length = metadata.length;
        unsigned char *bytes = malformed.mutableBytes;
        bytes[metadata.length-2] = 0;
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EINVAL) return 7;
        bytes[metadata.length-2] = 0xFF;
        if (ashell_decode_exact_process_grant(malformed, handles, decoded, &count, &cwd) != EILSEQ) return 8;
        if (ashell_decode_exact_process_grant(metadata, @[], decoded, &count, &cwd) != EINVAL) return 9;
        if (ashell_encode_exact_process_grant(NULL, 0, -1, &metadata, &handles)) return 10;
        if (ashell_decode_exact_process_grant(metadata, handles, decoded, &count, &cwd) || count || cwd != -1) return 11;
        puts("exact-process-grant-wire-ok");
    }
    return 0;
}
