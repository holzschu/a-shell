#import <Foundation/Foundation.h>
#include <ctype.h>
#include <string.h>
#include <fcntl.h>
#include <sys/stat.h>
#include <unistd.h>

// Shared by the resource build and native dispatch. Never evaluate shell
// syntax or execute an absolute path supplied by a script.
static NSString *script_interpreter(NSString *file, BOOL installed, BOOL wrapperOnly, int pinned, const char **option) {
    *option = NULL;
    if (!file) return nil;
    struct stat info;
    if (lstat(file.fileSystemRepresentation, &info) || !S_ISREG(info.st_mode)) return nil;
    if (installed && access(file.fileSystemRepresentation, X_OK)) return nil;
    int fd = pinned >= 0 ? pinned : open(file.fileSystemRepresentation, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK);
    if (fd < 0) return nil;
    struct stat st;
    char header[1024];
    ssize_t n = -1;
    if (!fstat(fd, &st) && S_ISREG(st.st_mode) && st.st_dev == info.st_dev && st.st_ino == info.st_ino &&
        (!installed || (st.st_uid == getuid() && (st.st_mode & S_IXUSR))))
        n = read(fd, header, sizeof header);
    if (pinned < 0) close(fd);
    if (n < 3 || memcmp(header, "#!", 2)) return nil;
    const char *end = memchr(header, '\n', n);
    if (!end) return nil;
    for (const char *p = header; p < end; p++)
        if ((*p < 0x20 && *p != '\t') || *p > 0x7e) return nil;
    NSString *line = [[NSString alloc] initWithBytes:header + 2 length:end - header - 2 encoding:NSASCIIStringEncoding];
    if (wrapperOnly && ![line isEqualToString:@"/bin/sh"] && ![line isEqualToString:@" /bin/sh"]) return nil;
    NSMutableArray<NSString *> *words = [NSMutableArray array];
    for (NSString *word in [line componentsSeparatedByCharactersInSet:NSCharacterSet.whitespaceCharacterSet])
        if (word.length) [words addObject:word];
    BOOL env = [words.firstObject isEqualToString:@"/usr/bin/env"];
    if (env) [words removeObjectAtIndex:0];
    if (!words.count || words.count > 2) return nil;
    NSString *name = words.firstObject;
    if (!env) {
        // pip entry points keep the build path or an obsolete app UUID.
        if ([name hasPrefix:@"/"] && ([name hasSuffix:@"/Library/bin/python3"] ||
                                       [name hasSuffix:@"/Library/bin/python3.13"]))
            name = @"python3";
        else if ([name isEqualToString:@"./perl"]) name = @"perl";
        else if ([name hasPrefix:@"/bin/"] || [name hasPrefix:@"/usr/bin/"] || [name hasPrefix:@"/usr/local/bin/"]) {
            NSString *dir = name.stringByDeletingLastPathComponent;
            if (![@[@"/bin", @"/usr/bin", @"/usr/local/bin"] containsObject:dir]) return nil;
            name = name.lastPathComponent;
        }
    }
    const char *key = name.UTF8String;
    if (!key || !isalnum((unsigned char)*key) || strspn(key,
        "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_+.-") != strlen(key)) return nil;
    if ([name isEqualToString:@"sh"]) name = @"dash";
    if ([name isEqualToString:@"python"]) name = @"python3";
    if ([name isEqualToString:@"awk"]) *option = "-f";
    if (words.count == 2) {
        if (*option) return [words.lastObject isEqualToString:@"-f"] ? name : nil;
        if ([name isEqualToString:@"perl"] && [words.lastObject isEqualToString:@"-w"]) *option = "-w";
        else if ([name isEqualToString:@"python3"] && [words.lastObject isEqualToString:@"-O"]) *option = "-O";
        else return nil;
    }
    return name;
}

// Never follow a redirected Library or bin when creating app file grants.
static NSString *installed_script_bin(NSString *home) {
    if (!home.length) return nil;
    NSString *dir = home;
    for (NSString *part in @[@"Library", @"bin"]) {
        dir = [dir stringByAppendingPathComponent:part];
        struct stat st;
        if (lstat(dir.fileSystemRepresentation, &st) || !S_ISDIR(st.st_mode)) return nil;
    }
    return dir;
}

// Return a bookmark only for the executable that was inspected.
static inline NSData *script_bookmark(NSString *file, int descriptor) {
    NSURL *url = [NSURL fileURLWithPath:file isDirectory:NO];
    NSData *data = [url bookmarkDataWithOptions:0 includingResourceValuesForKeys:nil relativeToURL:nil error:nil];
    if (!data) return nil;
    BOOL stale = NO;
    NSURL *target = [NSURL URLByResolvingBookmarkData:data options:NSURLBookmarkResolutionWithoutUI |
        NSURLBookmarkResolutionWithoutImplicitStartAccessing relativeToURL:nil bookmarkDataIsStale:&stale error:nil];
    if (stale || ![target.path isEqualToString:file]) return nil;
    struct stat original, current;
    if (fstat(descriptor, &original) || lstat(target.fileSystemRepresentation, &current) ||
        !S_ISREG(current.st_mode) || current.st_dev != original.st_dev || current.st_ino != original.st_ino ||
        current.st_uid != getuid() || !(current.st_mode & S_IXUSR)) return nil;
    return data;
}
