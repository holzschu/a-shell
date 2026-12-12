#ifndef ASHELL_PROCESS_GRANT_WIRE_H
#define ASHELL_PROCESS_GRANT_WIRE_H

#import <Foundation/Foundation.h>
#include "ProcessGrant.h"

// Same-bundle wire: signed 32-bit words, followed by optional NUL-terminated
// UTF-8 labels. One handle per slot and, if present, a final cwd handle.
// A negative tag cannot be a valid first slot in the extra-slot protocol.
enum { ASHELL_EXACT_GRANT_V1 = -1 };

static inline int ashell_encode_exact_process_grant(const ashell_process_grant_slot *slots,
                                                    size_t count, int cwd,
                                                    NSData **metadata, NSArray<NSFileHandle *> **handles) {
    ashell_owned_process_grant owned;
    int error = ashell_copy_exact_process_grant(slots, count, cwd, &owned);
    if (error) return error;
    int32_t header[] = {ASHELL_EXACT_GRANT_V1, (int32_t)count, cwd >= 0};
    NSMutableData *data = [NSMutableData dataWithBytes:header length:sizeof(header)];
    NSMutableArray<NSFileHandle *> *files = [NSMutableArray arrayWithCapacity:count + header[2]];
    for (size_t i = 0; i < owned.count; i++) {
        ashell_process_grant_slot slot = owned.slots[i];
        size_t bytes = slot.label ? strlen(slot.label) + 1 : 0;
        if (bytes && ![[NSString alloc] initWithBytes:slot.label length:bytes-1 encoding:NSUTF8StringEncoding]) {
            error = EILSEQ;
            break;
        }
        int32_t record[] = {slot.descriptor.slot, slot.descriptor.flags, (int32_t)bytes};
        [data appendBytes:record length:sizeof(record)];
        if (bytes) [data appendBytes:slot.label length:bytes];
        [files addObject:[[NSFileHandle alloc] initWithFileDescriptor:slot.descriptor.fd closeOnDealloc:YES]];
        owned.slots[i].descriptor.fd = -1;
    }
    if (!error && owned.cwd >= 0) {
        [files addObject:[[NSFileHandle alloc] initWithFileDescriptor:owned.cwd closeOnDealloc:YES]];
        owned.cwd = -1;
    }
    ashell_close_process_grant(&owned);
    if (error) return error;
    *metadata = data;
    *handles = files;
    return 0;
}

// Output is valid only while metadata and handles stay alive and unchanged.
// The recipient must use ashell_copy_exact_process_grant to validate native
// descriptor types and mode before publishing an exact table.
static inline int ashell_decode_exact_process_grant(NSData *metadata, NSArray<NSFileHandle *> *handles,
                                                    ashell_process_grant_slot *slots,
                                                    size_t *count, int *cwd) {
    *count = 0;
    *cwd = -1;
    if (!metadata || !handles) return EINVAL;
    const size_t words = 3 * sizeof(int32_t);
    if (metadata.length < words) return EINVAL;
    if (metadata.length > words * (1 + ASHELL_PROCESS_DESCRIPTOR_LIMIT) + ASHELL_GRANT_LABEL_LIMIT) return E2BIG;
    const unsigned char *bytes = metadata.bytes;
    int32_t header[3];
    memcpy(header, bytes, words);
    if (header[0] != ASHELL_EXACT_GRANT_V1 || header[1] < 0 || header[2] < 0 || header[2] > 1) return EINVAL;
    if (header[1] > ASHELL_PROCESS_DESCRIPTOR_LIMIT) return E2BIG;
    if (handles.count != (size_t)header[1] + (size_t)header[2]) return EINVAL;
    size_t offset = words;
    size_t labels = ASHELL_GRANT_LABEL_LIMIT;
    for (size_t i = 0; i < (size_t)header[1]; i++) {
        if (metadata.length - offset < words) return EINVAL;
        int32_t record[3];
        memcpy(record, bytes + offset, words);
        offset += words;
        if (record[2] < 0 || (size_t)record[2] > metadata.length - offset) return EINVAL;
        if ((size_t)record[2] > labels) return E2BIG;
        const char *label = record[2] ? (const char *)bytes + offset : NULL;
        if (label && (record[2] < 2 || label[record[2]-1] != '\0' || memchr(label, '\0', record[2]-1))) return EINVAL;
        if (label && ![[NSString alloc] initWithBytes:label length:record[2]-1 encoding:NSUTF8StringEncoding]) return EILSEQ;
        NSFileHandle *handle = handles[i];
        if (![handle isKindOfClass:NSFileHandle.class] || handle.fileDescriptor < 0) return EBADF;
        slots[i] = (ashell_process_grant_slot){{handle.fileDescriptor, record[0], record[1]}, label};
        offset += (size_t)record[2];
        labels -= (size_t)record[2];
    }
    if (offset != metadata.length) return EINVAL;
    if (header[2]) {
        NSFileHandle *handle = handles[header[1]];
        if (![handle isKindOfClass:NSFileHandle.class] || handle.fileDescriptor < 0) return EBADF;
        *cwd = handle.fileDescriptor;
    }
    *count = (size_t)header[1];
    return 0;
}

#endif
