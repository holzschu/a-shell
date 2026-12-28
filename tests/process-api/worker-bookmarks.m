// The XPC decoder must accept folder bookmark data separately from the
// string environment on all child launch paths.
#import "PaneWire.h"

int main(void) {
    @autoreleasepool {
        NSXPCInterface *wire = ashell_pane_wire_interface();
        SEL methods[] = {
            NSSelectorFromString(@"prepareIndexedWasmKitV1:arguments:descriptors:handles:image:continuation:cwd:home:documents:bookmarks:probe:env:cols:rows:tty:separateStderr:reply:"),
            NSSelectorFromString(@"prepareIndexedSpawnPaneV1:arguments:descriptors:handles:image:cwd:home:documents:bookmarks:probe:env:cols:rows:tty:separateStderr:reply:"),
            NSSelectorFromString(@"prepareNativeSpawnPaneV1:command:arguments:descriptors:handles:cwd:home:documents:bookmarks:probe:env:reply:")
        };
        for (unsigned i = 0; i < 3; i++) {
            SEL method = methods[i];
            if (!protocol_getMethodDescription(@protocol(AShellPaneWire), method, YES, YES).name) return 1;
            NSUInteger slot = i == 0 ? 9 : 8;
            NSSet *folders = [wire classesForSelector:method argumentIndex:slot ofReply:NO];
            NSSet *env = [wire classesForSelector:method argumentIndex:slot + 2 ofReply:NO];
            if (![folders containsObject:NSArray.class] || ![folders containsObject:NSData.class] ||
                [folders containsObject:NSString.class] || ![env containsObject:NSString.class]) return 2;
        }
    }
    return 0;
}
