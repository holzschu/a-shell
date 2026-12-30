// Compile on macOS with the ios_system headers and an empty UIKit/UIKit.h
// in the include path. Run the executable inside a disposable .app bundle.
// clang -fobjc-arc -DASHELL_HOST_PANE -I"$headers" -framework Foundation \
//   -Wl,-dead_strip -Wl,-undefined,dynamic_lookup -Wl,-exported_symbol,_ios_stage_command_exec \
//   ShellWorkers/NativePane.m tests/worker-stock-arguments.m -o "$fixture.app/check"
#import <Foundation/Foundation.h>
#include "../ShellWorkers/NativePane.h"
#include <assert.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

// Observe the vector at the ios_system boundary before the image is replaced.
static unsigned staged;
const void *ios_getContext(void) { return "scene"; }

int ios_stage_command_exec(const char *command, char *const argv[], char *const envp[],
                           const int streams[3], int directory) {
    staged++;
    const char *option = getenv("OPTION");
    assert(!strcmp(command, getenv("INTERPRETER")));
    assert(!strcmp(argv[0], command));
    int index = 1;
    if (option) assert(!strcmp(argv[index++], option));
    assert(!strcmp(argv[index++], getenv("SCRIPT")));
    assert(!strcmp(argv[index++], "two words") && !strcmp(argv[index++], "") && !argv[index]);
    return 0;
}

static void check(const char *path, char **argv, int expected) {
    staged = 0;
    assert(ashell_worker_stage_native_exec(path, argv, NULL, NULL, -1) == expected);
    assert(staged == (expected == 0 ? 1 : 0));
}

int main(void) {
    @autoreleasepool {
        NSString *root = NSBundle.mainBundle.resourcePath;
        assert([root.pathExtension isEqualToString:@"app"]);
        char *argv[] = {"ignored", "two words", "", NULL};
        NSString *suffix = @"/Library/bin/python3";
        NSString *valid = [NSString stringWithFormat:@"#!/%0*d%@\n", 1023 - 3 - (int)suffix.length, 0, suffix];
        NSString *truncated = [NSString stringWithFormat:@"#!/%0*d%@ -I\n", 1024 - 3 - (int)suffix.length, 0, suffix];
        const struct {
            NSString *relative;
            NSString *header;
            const char *interpreter;
            const char *option;
        } cases[] = {
            {@"bin/warnings", @"#!/usr/bin/env perl -w\n", "perl", "-w"},
            {@"Library/bin/optimized", @"#!/usr/bin/python -O\n", "python3", "-O"},
            {@"Library/bin/stale", @"#!/private/var/containers/Bundle/Application/OLD/a-Shell-mini.app/Library/bin/python3\n", "python3", NULL},
            {@"Library/bin/root-python", @"#!/Library/bin/python3\n", "python3", NULL},
            {@"Library/bin/root-python-versioned", @"#!/Library/bin/python3.13\n", "python3", NULL},
            {@"bin/lua-script", @"#! lua\n", "lua", NULL},
            {@"bin/jsi", @"#!python\n", "python3", NULL},
            {@"bin/long-valid", valid, "python3", NULL},
            {@"bin/truncated", truncated, NULL, NULL},
            {@"bin/nbsp-path", @"#!/old\u00a0path/Library/bin/python3\n", NULL, NULL},
            {@"bin/non-ascii", @"#!/old\u00e9/Library/bin/python3.13\n", NULL, NULL},
            {@"bin/nul-path", @"#!/old\0path/Library/bin/python3\n", NULL, NULL},
            {@"bin/nul-short", @"#!py\0thon\n", NULL, NULL},
            {@"bin/unsupported", @"#!/usr/bin/perl -e\n", NULL, NULL},
            {@"bin/env-argument", @"#!/usr/bin/env unknown /Library/bin/python3\n", NULL, NULL},
            {@"bin/sh-argument", @"#!/bin/sh -c /Library/bin/python3\n", NULL, NULL},
        };
        for (size_t i = 0; i < sizeof(cases) / sizeof(cases[0]); i++) {
            NSString *file = [root stringByAppendingPathComponent:cases[i].relative];
            assert([NSFileManager.defaultManager createDirectoryAtPath:file.stringByDeletingLastPathComponent
                withIntermediateDirectories:YES attributes:nil error:nil]);
            assert([cases[i].header writeToFile:file atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            assert(!chmod(file.fileSystemRepresentation, 0644));
            setenv("SCRIPT", file.fileSystemRepresentation, 1);
            setenv("INTERPRETER", cases[i].interpreter ?: "rejected", 1);
            if (cases[i].option) setenv("OPTION", cases[i].option, 1);
            else unsetenv("OPTION");
            int expected = cases[i].interpreter ? 0 : ENOENT;
            check(file.fileSystemRepresentation, argv, expected);
            check(file.lastPathComponent.UTF8String, argv, expected);
        }
        NSString *link = [root stringByAppendingPathComponent:@"bin/linked-script"];
        if (![[NSFileManager defaultManager] destinationOfSymbolicLinkAtPath:link error:nil])
            assert(!symlink("warnings", link.fileSystemRepresentation));
        check(link.fileSystemRepresentation, argv, ENOENT);
        check("/tmp/bin/warnings", argv, ENOENT);
    }
}
