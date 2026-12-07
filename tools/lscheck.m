#import <Foundation/Foundation.h>
#import <objc/runtime.h>
#import <objc/message.h>

int main(void) {
    @autoreleasepool {
        Class wsClass = NSClassFromString(@"LSApplicationWorkspace");
        if (!wsClass) { printf("no LSApplicationWorkspace\n"); return 1; }
        id ws = ((id (*)(id, SEL))objc_msgSend)((id)wsClass, sel_registerName("defaultWorkspace"));
        NSArray *apps = ((id (*)(id, SEL))objc_msgSend)(ws, sel_registerName("allInstalledApplications"));
        printf("total apps: %lu\n", (unsigned long)apps.count);
        int found = 0;
        for (id app in apps) {
            NSString *bid = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleIdentifier"));
            if ([bid containsString:@"hyni"] || [bid containsString:@"oreui"]) {
                NSString *path = ((id (*)(id, SEL))objc_msgSend)(app, sel_registerName("bundleURL"));
                printf("FOUND %s -> %s\n", bid.UTF8String, [path description].UTF8String);
                found = 1;
            }
        }
        if (!found) printf("not registered\n");
    }
    return 0;
}
