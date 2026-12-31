// Compile on macOS with the ios_system headers and an empty UIKit/UIKit.h
// in the include path. Run the executable inside a disposable .app bundle.
// clang -fobjc-arc -DASHELL_HOST_PANE -I"$headers" -framework Foundation \
//   -Wl,-dead_strip -Wl,-undefined,dynamic_lookup -Wl,-exported_symbol,_ios_stage_command_exec \
//   ShellWorkers/NativePane.m tests/worker-stock-arguments.m -o "$fixture.app/check"
// cp Resources/commandDictionary.plist Resources/texCommandsDictionary.plist "$fixture.app/"
// CFFIXED_USER_HOME="$fixture.app/Home" "$fixture.app/check"
#import <Foundation/Foundation.h>
#include "../ShellWorkers/NativePane.h"
#include "../ShellWorkers/ScriptInterpreter.h"
#include <assert.h>
#include <errno.h>
#include <sys/stat.h>
#include <unistd.h>

// Observe the vector at the ios_system boundary before the image is replaced.
extern void ashell_register_stock_wasm3(void);
int ios_executable(const char *command) { return 0; }
void replaceCommand(NSString *name, NSString *function, bool all) {}
static unsigned staged;
const void *ios_getContext(void) { return "scene"; }

int ios_stage_command_exec(const char *command, char *const argv[], char *const envp[],
                           const int streams[3], int directory) {
    staged++;
    const char *option = getenv("OPTION");
    assert(!strcmp(command, getenv("INTERPRETER")));
    if (!strcmp(command, "collision")) {
        assert(!strcmp(argv[0], "collision"));
        assert(!strcmp(argv[1], "two words") && !strcmp(argv[2], "") && !argv[3]);
        return 0;
    }
    assert(!strcmp(argv[0], !strcmp(command, "dash") ? "sh" : command));
    int index = 1;
    if (!strcmp(command, "dash") && !strcmp(argv[index], "-c")) {
        assert(!strcmp(argv[index++], "-c"));
        assert(!strcmp(argv[index++], "exec \"$@\""));
        assert(!strcmp(argv[index++], "sh"));
        assert(!strcmp(argv[index++], "texlua"));
    }
    if (getenv("TEST_SCRIPT_MODULE")) assert(!strcmp(argv[index++], getenv("TEST_SCRIPT_MODULE")));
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
            {@"bin/awk-runner", @"#!/usr/bin/env awk\n", "awk", "-f"},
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

        NSString *image = [root stringByAppendingPathComponent:@"bin/collision"];
        NSString *other = [root stringByAppendingPathComponent:@"Library/bin/collision"];
        assert([[NSData dataWithBytes:"\0asm\1\0\0\0" length:8] writeToFile:image atomically:YES]);
        assert([@"#!perl\n" writeToFile:other atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        ashell_register_stock_wasm3();
        setenv("INTERPRETER", "collision", 1);
        check("collision", argv, 0);
        check(image.fileSystemRepresentation, argv, 0);
        setenv("INTERPRETER", "perl", 1);
        setenv("SCRIPT", other.fileSystemRepresentation, 1);
        unsetenv("OPTION");
        check(other.fileSystemRepresentation, argv, 0);

        NSString *modulePath = [image stringByAppendingPathExtension:@"wasm3"];
        assert([[NSData dataWithBytes:"\0asm\1\0\0\0" length:8] writeToFile:modulePath atomically:YES]);
        setenv("INTERPRETER", "collision", 1);
        for (NSString *line in @[@"#!python3", @"#!perl -w", @"#!/usr/bin/python -O",
                                 @"#!/usr/bin/env awk", @"#!/usr/bin/env sh", @"#!/bin/dash"]) {
            assert([[line stringByAppendingString:@"\n"] writeToFile:image atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            check("collision", argv, 0);
            check(image.fileSystemRepresentation, argv, 0);
        }

        setenv("INTERPRETER", "dash", 1);
        setenv("SCRIPT", image.fileSystemRepresentation, 1);
        for (NSString *line in @[@"#!/bin/sh\n", @"#! /bin/sh\n"]) {
            assert([line writeToFile:image atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            check("collision", argv, 0);
            check(image.fileSystemRepresentation, argv, 0);
        }

        // Only write inside a disposable home supplied by the test runner.
        NSString *home = NSHomeDirectory();
        assert([home isEqualToString:[root stringByAppendingPathComponent:@"Home"]]);
        NSString *bin = [home stringByAppendingPathComponent:@"Library/bin"];
        assert([NSFileManager.defaultManager createDirectoryAtPath:bin withIntermediateDirectories:YES attributes:nil error:nil]);
        NSString *user = [bin stringByAppendingPathComponent:@"my.tool"];
        assert([@"#!/private/var/containers/Bundle/Application/OLD/App.app/Library/bin/python3\n"
            writeToFile:user atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        unsetenv("OPTION");
        setenv("SCRIPT", user.fileSystemRepresentation, 1);
        setenv("INTERPRETER", "python3", 1);
        assert(!chmod(user.fileSystemRepresentation, 0644));
        check(user.fileSystemRepresentation, argv, ENOENT);
        assert(!chmod(user.fileSystemRepresentation, 0755));
        check(user.fileSystemRepresentation, argv, 0);
        int original = open(user.fileSystemRepresentation, O_RDONLY);
        assert(original >= 0);
        assert(script_bookmark(user, original));
        assert([@"#!perl\n" writeToFile:user atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!chmod(user.fileSystemRepresentation, 0755));
        assert(!script_bookmark(user, original));
        close(original);
        NSString *alias = [bin stringByAppendingPathComponent:@"linked"];
        if (![NSFileManager.defaultManager destinationOfSymbolicLinkAtPath:alias error:nil])
            assert(!symlink("my.tool", alias.fileSystemRepresentation));
        check(alias.fileSystemRepresentation, argv, ENOENT);
        check("/tmp/Library/bin/my.tool", argv, ENOENT);

        assert([@"#!/usr/bin/env texlua\n" writeToFile:user atomically:YES encoding:NSUTF8StringEncoding error:nil]);
        assert(!chmod(user.fileSystemRepresentation, 0755));
        setenv("INTERPRETER", "dash", 1);
        check(user.fileSystemRepresentation, argv, [NSBundle.mainBundle pathForResource:@"texCommandsDictionary" ofType:@"plist"] ? 0 : ENOENT);

        NSString *modules = [home stringByAppendingPathComponent:@"Documents/bin"];
        assert([NSFileManager.defaultManager createDirectoryAtPath:modules withIntermediateDirectories:YES attributes:nil error:nil]);
        for (NSString *header in @[@"#!/usr/bin/env bash\n", @"#!/bin/bash\n", @"#!/usr/bin/env samplelang\n"]) {
            NSString *module = [modules stringByAppendingPathComponent:
                [header containsString:@"samplelang"] ? @"samplelang.wasm" : @"bash.wasm3"];
            assert([header writeToFile:user atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            assert(!chmod(user.fileSystemRepresentation, 0755));
            assert([@"invalid" writeToFile:module atomically:YES encoding:NSUTF8StringEncoding error:nil]);
            check(user.fileSystemRepresentation, argv, ENOENT);
            assert([[NSData dataWithBytes:"\0asm\1\0\0\0" length:8] writeToFile:module atomically:YES]);
            setenv("INTERPRETER", "wasmkit", 1);
            setenv("TEST_SCRIPT_MODULE", module.fileSystemRepresentation, 1);
            check(user.fileSystemRepresentation, argv, 0);
            unsetenv("TEST_SCRIPT_MODULE");
        }
    }
}
