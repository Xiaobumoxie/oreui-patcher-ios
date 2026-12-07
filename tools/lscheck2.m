#import <Foundation/Foundation.h>
#import <objc/message.h>

int main(void) {
    @autoreleasepool {
        Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
        id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsClass, sel_registerName("defaultWorkspace"));
        NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allInstalledApplications"));
        printf("total=%lu\n", (unsigned long)apps.count);
        for (id app in apps) {
            NSString *bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
            if ([bid containsString:@"hyni"] || [bid containsString:@"oreui"]) {
                printf("found %s\n", bid.UTF8String);
                for (NSString *sel in @[@"bundleURL", @"bundleContainerURL", @"dataContainerURL", @"applicationType"]) {
                    SEL s = sel_registerName(sel.UTF8String);
                    if ([app respondsToSelector:s]) {
                        id v = ((id (*)(id, SEL))objc_msgSend)(app, s);
                        printf("  %s = %s\n", sel.UTF8String, [v description].UTF8String);
                    }
                }
            }
        }
    }
    return 0;
}
