#import <Foundation/Foundation.h>
#import <objc/message.h>

static id send0(id o, const char *sel) { return ((id (*)(id, SEL))objc_msgSend)(o, sel_registerName(sel)); }

int main(void) {
    @autoreleasepool {
        Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
        id ws = send0((id)wsClass, "defaultWorkspace");

        // 1. does LS know about us at all?
        NSArray *apps = send0(ws, "allInstalledApplications");
        for (id app in apps) {
            NSString *bid = send0(app, "bundleIdentifier");
            if ([bid containsString:@"hyni"]) {
                printf("app: %s\n", bid.UTF8String);
                for (NSString *sel in @[@"claimedDocumentTypes", @"documentTypes", @"supportedDocumentTypes"]) {
                    SEL s2 = sel_registerName(sel.UTF8String);
                    if ([app respondsToSelector:s2]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(app, s2);
                        printf("  %s: %s\n", sel.UTF8String, [v description].UTF8String);
                    }
                }
            }
        }

        // 2. who can open a .ipa?
        NSString *path = (NSProcessInfo.processInfo.arguments.count > 1)
            ? NSProcessInfo.processInfo.arguments[1]
            : @"/var/mobile/lsdocs_test.ipa";
        NSURL *url = [NSURL fileURLWithPath:path];
        id handlers = ((id (*)(id, SEL, id))objc_msgSend)(ws, sel_registerName("applicationsAvailableForOpeningURL:"), url);
        printf("handlers for .ipa: %s\n", [handlers description].UTF8String);
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
    }
    return 0;
}
