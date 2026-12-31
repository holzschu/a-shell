// Build tool. Use the same parser as the app, before iOS strips execute bits.
#import "ScriptInterpreter.h"

int main(int argc, char **argv) {
    @autoreleasepool {
        if (argc != 3) return 1;
        NSString *plist = @(argv[1]);
        NSDictionary *catalog = [NSDictionary dictionaryWithContentsOfFile:plist];
        if (!catalog) return 1;
        NSFileManager *files = NSFileManager.defaultManager;
        for (NSString *relative in @[@"bin", @"Library/bin"]) {
            NSString *dir = [plist.stringByDeletingLastPathComponent stringByAppendingPathComponent:relative];
            if (![files fileExistsAtPath:dir]) continue;
            NSArray *entries = [files contentsOfDirectoryAtPath:dir error:nil];
            if (!entries) return 1;
            for (NSString *entry in entries) {
                if ([entry containsString:@"."]) continue;
                const char *option;
                NSString *name = script_interpreter([dir stringByAppendingPathComponent:entry], NO, NO, -1, &option);
                if (!name || !catalog[name]) continue;
                NSString *path = [@(argv[2]) stringByAppendingPathComponent:entry];
                if (![files createFileAtPath:path contents:nil attributes:@{NSFilePosixPermissions: @0755}]) return 1;
            }
        }
        return 0;
    }
}
