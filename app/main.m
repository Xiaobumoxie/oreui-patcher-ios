// OreUI Patcher for iOS — native app version of the OreUI_Patcher tool.
// Core patch logic ported from main.py; IPA is rewritten entry-by-entry without
// ever unpacking the whole archive.

#import <UIKit/UIKit.h>
#import <ImageIO/ImageIO.h>
#import <Foundation/Foundation.h>
#import <CoreFoundation/CoreFoundation.h>
#import <CommonCrypto/CommonDigest.h>
#if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
#import <UniformTypeIdentifiers/UniformTypeIdentifiers.h>
#endif

#include <math.h>
#include <mach/mach.h>
#include <mach/task_info.h>
#include <stdatomic.h>
#include <string.h>
#include <stdlib.h>
#include <sys/utsname.h>
#include <sys/stat.h>
#include <errno.h>
#include <limits.h>
#include <stdio.h>

#include "macho.h"
#include "inject.h"
#include "zipipa.h"
#import "OPShaderSupport.h"

/* SecTask is the public Security.framework API used to read our own entitlements.
   The SDK in this environment does not ship SecTask.h, so declare the two symbols
   we need explicitly. */
typedef const struct __SecTask *OPSecTaskRef;
extern OPSecTaskRef SecTaskCreateFromSelf(CFAllocatorRef allocator);
extern CFTypeRef SecTaskCopyValueForEntitlement(OPSecTaskRef task, CFStringRef entitlement, CFErrorRef *error);

static const uint8_t kPatchBytes[8] = {0x00, 0x00, 0x80, 0x52, 0xC0, 0x03, 0x5F, 0xD6};

static const NSInteger OPInjectModeIndex = 1;
static const NSInteger OPShaderModeIndex = 2;


/* 处理中可随时取消；主线程发出请求，后台引擎在各阶段检查。 */
static _Atomic int gOPCancelRequested = 0;

static BOOL OPCancelRequested(void)
{
    return atomic_load_explicit(&gOPCancelRequested, memory_order_relaxed) != 0;
}

static void OPCancelRequest(void)
{
    atomic_store_explicit(&gOPCancelRequested, 1, memory_order_relaxed);
}

static void OPCancelReset(void)
{
    atomic_store_explicit(&gOPCancelRequested, 0, memory_order_relaxed);
}

/* ------------------------------------------------------------------ */
/* Colours (iOS 12 has no dynamic colours, so fall back politely)      */
/* ------------------------------------------------------------------ */

static UIColor *OPGroupedBG(void)
{
    if (@available(iOS 13.0, *)) return [UIColor systemGroupedBackgroundColor];
    return [UIColor colorWithRed:0.949f green:0.949f blue:0.969f alpha:1.0f];
}

static UIColor *OPCardBG(void)
{
    if (@available(iOS 13.0, *)) return [UIColor secondarySystemGroupedBackgroundColor];
    return [UIColor whiteColor];
}

static UIColor *OPLabelColor(void)
{
    if (@available(iOS 13.0, *)) return [UIColor labelColor];
    return [UIColor blackColor];
}

static UIColor *OPSecondaryLabelColor(void)
{
    BOOL high = UIAccessibilityDarkerSystemColorsEnabled();
    if (@available(iOS 13.0, *)) {
        return [UIColor colorWithDynamicProvider:^UIColor *(UITraitCollection *tc) {
            BOOL dark = (tc.userInterfaceStyle == UIUserInterfaceStyleDark);
            if (dark) return [UIColor colorWithWhite:(high ? 0.96f : 0.82f) alpha:1.0f];
            return [UIColor colorWithWhite:(high ? 0.20f : 0.32f) alpha:1.0f];
        }];
    }
    return [UIColor colorWithWhite:(high ? 0.20f : 0.32f) alpha:1.0f];
}

static UIColor *OPAccentColor(void)
{
    if (@available(iOS 13.0, *)) return [UIColor systemBlueColor];
    return [UIColor colorWithRed:0.0f green:0.478f blue:1.0f alpha:1.0f];
}

static UIColor *OPRedColor(void)
{
    if (@available(iOS 13.0, *)) return [UIColor systemRedColor];
    return [UIColor colorWithRed:1.0f green:0.231f blue:0.188f alpha:1.0f];
}

static UIColor *OPSeparatorColor(void)
{
    if (@available(iOS 13.0, *)) return [UIColor separatorColor];
    return [UIColor colorWithWhite:0.78f alpha:1.0f];
}

static UIColor *OPProgressTrackColor(void)
{
    if (@available(iOS 13.0, *)) return [UIColor tertiarySystemFillColor];
    return [UIColor colorWithWhite:0.90f alpha:1.0f];
}

static UIFont *OPmonoFont(CGFloat size)
{
    UIFont *base;
    if (@available(iOS 13.0, *)) base = [UIFont monospacedSystemFontOfSize:size weight:UIFontWeightRegular];
    else base = [UIFont fontWithName:@"Menlo" size:size] ?: [UIFont systemFontOfSize:size];
    /* 日志也跟随动态字体；默认字号下仍是 12pt 等宽字体 */
    return [[UIFontMetrics metricsForTextStyle:UIFontTextStyleCaption1] scaledFontForFont:base];
}

static UIFont *OPFont(UIFontTextStyle style, UIFontWeight weight)
{
    UIFont *base = [UIFont preferredFontForTextStyle:style];
    UIFontDescriptor *d = [base.fontDescriptor fontDescriptorWithSymbolicTraits:
                           weight >= UIFontWeightSemibold ? UIFontDescriptorTraitBold : 0];
    UIFont *f = d ? [UIFont fontWithDescriptor:d size:0] : base;
    return [[UIFontMetrics metricsForTextStyle:style] scaledFontForFont:f];
}

static void OPConfigureButtonTitle(UIButton *b)
{
    b.titleLabel.numberOfLines = 0;
    b.titleLabel.textAlignment = NSTextAlignmentCenter;
    b.titleLabel.lineBreakMode = NSLineBreakByWordWrapping;
    b.titleLabel.adjustsFontForContentSizeCategory = YES;
}

static BOOL OPReduceMotionEnabled(void)
{
    return UIAccessibilityIsReduceMotionEnabled();
}

static BOOL OPIncreaseContrastEnabled(void)
{
    return UIAccessibilityDarkerSystemColorsEnabled();
}

static BOOL OPButtonShapesEnabled(void)
{
    if (@available(iOS 14.0, *)) return UIAccessibilityButtonShapesEnabled();
    return NO;
}

static NSString *const kOPModernUIStyleKey = @"OPUseModernUI";

/* 新 UI 只服务 iOS 14+；iOS 14 以前强制经典样式，不显示开关。 */
static BOOL OPSupportsNewUIStyle(void)
{
    /* 本机自测钩子：在 iOS 14+ 上模拟 iOS 13 的强制经典分支。 */
    if (getenv("OP_FORCE_LEGACY_UI_OS")) return NO;
    if (@available(iOS 14.0, *)) return YES;
    return NO;
}

static BOOL OPModernUIEnabled(void)
{
    /* 即使旧持久化数据里是 true，iOS 14 以前也强制关闭。 */
    if (!OPSupportsNewUIStyle()) return NO;
    const char *env = getenv("OP_MODERN_UI");
    if (env && *env) return atoi(env) != 0;
    NSUserDefaults *defaults = [NSUserDefaults standardUserDefaults];
    if ([[defaults objectForKey:kOPModernUIStyleKey] isKindOfClass:[NSNumber class]]) {
        return [defaults boolForKey:kOPModernUIStyleKey];
    }
    return YES;
}

/* 关闭新 UI 时，语言和清理日志也回到系统弹窗；打开时使用应用内面板。 */
static BOOL OPUseNewDialogs(void)
{
    return OPModernUIEnabled();
}

static void OPAnimateIOSS15(NSTimeInterval duration15, NSTimeInterval durationLegacy,
                            UIViewAnimationOptions legacyOptions,
                            void (^animations)(void), void (^completion)(BOOL))
{
    if (!animations) return;
    if (OPReduceMotionEnabled()) {
        [UIView animateWithDuration:durationLegacy
                              delay:0
                            options:(legacyOptions | UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:animations
                         completion:completion];
    } else if (OPModernUIEnabled()) {
        [UIView animateWithDuration:duration15
                              delay:0
             usingSpringWithDamping:0.86
              initialSpringVelocity:0.25
                            options:(UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:animations
                         completion:completion];
    } else {
        [UIView animateWithDuration:durationLegacy
                              delay:0
                            options:legacyOptions
                         animations:animations
                         completion:completion];
    }
}

/* 自定义控件的动态字体阈值：Apple 的“辅助功能字号”或系统最大两档普通字号 */
static BOOL OPLargeTextLayout(UIContentSizeCategory category)
{
    if (UIContentSizeCategoryIsAccessibilityCategory(category)) return YES;
    return [category isEqualToString:UIContentSizeCategoryExtraExtraLarge] ||
           [category isEqualToString:UIContentSizeCategoryExtraExtraExtraLarge];
}

/* 处理时间统一显示为 mm:ss 或 h:mm:ss；剩余时间向上取整，避免还没完就显示 00:00 */
static NSString *OPDurationString(NSTimeInterval seconds, BOOL roundUp)
{
    if (!isfinite(seconds) || seconds < 0) seconds = 0;
    if (seconds > 99.0 * 3600.0) seconds = 99.0 * 3600.0;
    NSInteger total = (NSInteger)(roundUp ? ceil(seconds) : floor(seconds));
    NSInteger h = total / 3600;
    NSInteger m = (total % 3600) / 60;
    NSInteger s = total % 60;
    if (h > 0) return [NSString stringWithFormat:@"%ld:%02ld:%02ld", (long)h, (long)m, (long)s];
    return [NSString stringWithFormat:@"%02ld:%02ld", (long)m, (long)s];
}

/* ------------------------------------------------------------------ */
/* Localisation (zh-Hans / zh-Hant / zh-HK / en / ja / ko)            */
/* ------------------------------------------------------------------ */

static NSString *const kOPLangDefaultsKey = @"OPLangCode";
static NSDictionary *gOPStrings = nil;
static NSString *gOPLangCode = nil;

static NSArray<NSArray<NSString *> *> *OPLangTable(void)
{
    return @[
        @[@"auto",    @"跟随系统"],
        @[@"zh-Hans", @"简体中文"],
        @[@"zh-Hant", @"繁體中文（台灣）"],
        @[@"zh-HK",   @"繁體中文（香港）"],
        @[@"en",      @"English"],
        @[@"ja",      @"日本語"],
        @[@"ko",      @"한국어"],
    ];
}

static NSString *OPResolvedLang(void)
{
    const char *env = getenv("OP_LANG");
    if (env && *env) return [NSString stringWithUTF8String:env];
    NSString *code = [[NSUserDefaults standardUserDefaults] stringForKey:kOPLangDefaultsKey];
    if (code.length && ![code isEqualToString:@"auto"]) return code;
    for (NSString *lang in [NSLocale preferredLanguages]) {
        if ([lang hasPrefix:@"zh-Hant"] || [lang hasPrefix:@"zh-TW"]) return @"zh-Hant";
        if ([lang hasPrefix:@"zh-HK"] || [lang hasPrefix:@"zh-MO"]) return @"zh-HK";
        if ([lang hasPrefix:@"zh"]) return @"zh-Hans";
        if ([lang hasPrefix:@"ja"]) return @"ja";
        if ([lang hasPrefix:@"ko"]) return @"ko";
        if ([lang hasPrefix:@"en"]) return @"en";
    }
    return @"zh-Hans";   /* 默认简体中文 */
}

static void OPLoadLanguage(void)
{
    NSString *code = OPResolvedLang();
    gOPStrings = nil;
    gOPLangCode = code;
    if ([code isEqualToString:@"zh-Hans"]) return;   /* source strings are zh-Hans */
    NSString *path = [[NSBundle mainBundle] pathForResource:code ofType:@"strings" inDirectory:@"Langs"];
    if (path) gOPStrings = [NSDictionary dictionaryWithContentsOfFile:path];
    if (!gOPStrings) gOPLangCode = @"zh-Hans";
}

static NSString *T(NSString *zh)
{
    if (!gOPLangCode) OPLoadLanguage();
    NSString *v = gOPStrings[zh];
    return v ?: zh;
}

static NSString *OPF(NSString *zhFmt, ...)
{
    NSString *fmt = T(zhFmt);
    va_list ap;
    va_start(ap, zhFmt);
    NSString *s = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);
    return s;
}

/* ---------------- build / device helpers ---------------- */

static NSString *OPAppVersionDisplayString(void)
{
    NSDictionary *info = [[NSBundle mainBundle] infoDictionary];
    return [NSString stringWithFormat:@"%@ (%@)",
            info[@"CFBundleShortVersionString"] ?: @"?",
            info[@"CFBundleVersion"] ?: @"?"];
}

static NSString *OPDeviceModelIdentifier(void)
{
    struct utsname u;
    if (uname(&u) == 0 && u.machine[0]) {
        return [NSString stringWithUTF8String:u.machine] ?: @"?";
    }
    return @"?";
}

static NSString *OPDeviceKind(void)
{
    UIDevice *d = [UIDevice currentDevice];
    NSString *model = d.model ?: @"";
    if ([model hasPrefix:@"iPad"]) return @"iPad";
    if ([model hasPrefix:@"iPhone"]) {
        if (CGRectGetWidth([UIScreen mainScreen].bounds) >= 600.0) {
            return @"iPhone（宽屏/折叠展开）";
        }
        return @"iPhone";
    }
    if ([model hasPrefix:@"iPod"]) return @"iPod";
    return model.length ? model : @"Unknown";
}

static NSString *OPModeDisplayName(NSInteger mode)
{
    if (mode == OPInjectModeIndex) return T(@"去 OreUI + 注入");
    if (mode == OPShaderModeIndex) return T(@"仅光影");
    return T(@"仅去 OreUI");
}

/* 1.10.1 只新增/补全默认值，不覆盖用户已有的风格、调试、模式、包名、压缩等设置。 */
static void OPMigrateSettingsIfNeeded(void)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSInteger schema = [d integerForKey:@"OPSettingsSchemaVersion"];
    if (schema < 1) {
        if ([d objectForKey:kOPModernUIStyleKey] == nil) {
            [d setBool:YES forKey:kOPModernUIStyleKey];
        }
        if ([d objectForKey:@"OPDebugEnabled"] == nil) {
            [d setBool:NO forKey:@"OPDebugEnabled"];
        }
        if ([d objectForKey:@"OPLastMode"] == nil) {
            [d setInteger:0 forKey:@"OPLastMode"];
        }
        if ([d objectForKey:@"OPCompressionLevel"] == nil) {
            [d setInteger:6 forKey:@"OPCompressionLevel"];
        }
        [d setInteger:1 forKey:@"OPSettingsSchemaVersion"];
    }
    NSString *shortVersion = [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"];
    if (shortVersion.length) [d setObject:shortVersion forKey:@"OPLastVersion"];
    [d synchronize];
}

/* ---------------- debug log ---------------- */

static BOOL gOPDebugOn = NO;
static NSString *gOPDebugPath = nil;
static CFAbsoluteTime gOPDebugStart = 0;

#define OP_GROUP_NUMBER @"1125588087"

static BOOL gOPCLI = NO;   /* 命令行模式：不做联网检查 */

static NSString *OPDocumentsPath(void)
{
    NSString *d = [NSSearchPathForDirectoriesInDomains(NSDocumentDirectory, NSUserDomainMask, YES) firstObject];
    if (d.length) return d;
    NSString *t = NSTemporaryDirectory();
    return t.length ? t : @"/tmp";   /* 极端情况下也不返回 nil，避免上层抛异常 */
}

static NSString *OPDebugPath(void)
{
    if (gOPDebugPath) return gOPDebugPath;
    NSString *docs = OPDocumentsPath();
    gOPDebugPath = [docs stringByAppendingPathComponent:@"OreUI-Debug.log"];
    return gOPDebugPath;
}

static unsigned long long OPFreeDiskBytes(void)
{
    NSDictionary *a = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:NULL];
    return [a[NSFileSystemFreeSize] unsignedLongLongValue];
}

static double OPResidentMB(void)
{
    struct mach_task_basic_info info;
    mach_msg_type_number_t count = MACH_TASK_BASIC_INFO_COUNT;
    if (task_info(mach_task_self(), MACH_TASK_BASIC_INFO,
                  (task_info_t)&info, &count) != KERN_SUCCESS) return -1;
    return (double)info.resident_size / (1024.0 * 1024.0);
}

static void OPDebugAppendString(NSString *text)
{
    if (!gOPDebugOn || text.length == 0) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = OPDebugPath();
    if (![fm fileExistsAtPath:path]) {
        [fm createFileAtPath:path contents:nil attributes:nil];
    }
    NSFileHandle *fh = [NSFileHandle fileHandleForWritingAtPath:path];
    if (!fh) return;
    @try {
        [fh seekToEndOfFile];
        [fh writeData:[text dataUsingEncoding:NSUTF8StringEncoding]];
    } @catch (NSException *e) {
        /* 写日志失败绝不能影响主流程 */
    } @finally {
        [fh closeFile];
    }
}

/* 级别：D=debug I=info W=warn E=error；category 用来分组（ui/engine/io/sys） */
static void OPDebugL(const char *level, const char *category, NSString *fmt, ...)
{
    if (!gOPDebugOn) return;
    va_list ap;
    va_start(ap, fmt);
    NSString *body = [[NSString alloc] initWithFormat:fmt arguments:ap];
    va_end(ap);

    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss.SSS";
    double up = (CFAbsoluteTimeGetCurrent() - gOPDebugStart) * 1000.0;
    OPDebugAppendString([NSString stringWithFormat:@"[%@ +%.0fms] %s/%-6s %@\n",
                         [df stringFromDate:[NSDate date]], up,
                         level, category ? category : "-", body]);
}

#define OPDebug(fmt, ...)      OPDebugL("I", "app",    fmt, ##__VA_ARGS__)
#define OPDebugUI(fmt, ...)    OPDebugL("I", "ui",     fmt, ##__VA_ARGS__)
#define OPDebugEng(fmt, ...)   OPDebugL("I", "engine", fmt, ##__VA_ARGS__)
#define OPDebugIO(fmt, ...)    OPDebugL("D", "io",     fmt, ##__VA_ARGS__)
#define OPDebugSys(fmt, ...)   OPDebugL("I", "sys",    fmt, ##__VA_ARGS__)
#define OPDebugWarn(fmt, ...)  OPDebugL("W", "app",    fmt, ##__VA_ARGS__)
#define OPDebugErr(fmt, ...)   OPDebugL("E", "app",    fmt, ##__VA_ARGS__)

static void OPHandleUncaughtException(NSException *e)
{
    OPDebugAppendString([NSString stringWithFormat:
        @"\n!!!! UNCAUGHT EXCEPTION %@: %@\n%@\n",
        e.name, e.reason,
        [e.callStackSymbols componentsJoinedByString:@"\n"]]);
}

static void OPInstallExceptionLogger(void)
{
    NSSetUncaughtExceptionHandler(&OPHandleUncaughtException);
}

static NSString *OPEnvironmentSummary(void)
{
    UIDevice *dev = [UIDevice currentDevice];
    CGRect screen = [UIScreen mainScreen].bounds;
    NSDictionary *attrs = [[NSFileManager defaultManager] attributesOfFileSystemForPath:NSHomeDirectory() error:NULL];
    unsigned long long total = [attrs[NSFileSystemSize] unsignedLongLongValue];
    NSString *bundlePath = [[NSBundle mainBundle] bundlePath] ?: @"?";
    NSString *docsPath = OPDocumentsPath();
    NSInteger mode = [[NSUserDefaults standardUserDefaults] integerForKey:@"OPLastMode"];
    if (mode < 0 || mode > OPShaderModeIndex) mode = 0;
    return [NSString stringWithFormat:
        @"%@ · 设备 %@（%@）· %@ %@ · 屏幕 %.0fx%.0f @%.0fx\n"
         "界面风格=%@ · 新 UI 开关=%@ · 强制经典=%d · 处理模式=%@ · 调试日志=%@\n"
         "bundle=%s\n"
         "docs=%s\n"
         "磁盘 可用 %.1f GB / 共 %.1f GB · 进程 %.0f MB · 语言 %@ · 低电量 %@ · 设置格式 %ld",
        OPAppVersionDisplayString(),
        OPDeviceKind(), OPDeviceModelIdentifier(),
        dev.systemName, dev.systemVersion,
        screen.size.width, screen.size.height, [UIScreen mainScreen].scale,
        OPModernUIEnabled() ? @"新 UI" : @"经典",
        OPSupportsNewUIStyle() ? @"显示" : @"隐藏（iOS<14）",
        (int)!OPSupportsNewUIStyle(),
        OPModeDisplayName(mode),
        [[NSUserDefaults standardUserDefaults] boolForKey:@"OPDebugEnabled"] ? @"开" : @"关",
        [bundlePath UTF8String],
        [docsPath UTF8String],
        (double)OPFreeDiskBytes() / 1073741824.0, (double)total / 1073741824.0,
        OPResidentMB(), OPResolvedLang(),
        [NSProcessInfo processInfo].lowPowerModeEnabled ? @"是" : @"否",
        (long)[[NSUserDefaults standardUserDefaults] integerForKey:@"OPSettingsSchemaVersion"]];
}
/* 「用…打开 / 分享」进来的文件会被 iOS 先放进 Documents/Inbox，
   我们用完（复制到 Documents）后要把这份原件清掉，否则会一直躺着占空间。 */
static void OPCleanInbox(NSTimeInterval olderThan, NSSet<NSString *> *exclude)
{
    NSString *docs = OPDocumentsPath();
    NSString *inbox = [docs stringByAppendingPathComponent:@"Inbox"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:inbox error:NULL];
    NSDate *now = [NSDate date];
    for (NSString *name in items) {
        NSString *path = [inbox stringByAppendingPathComponent:name];
        if (exclude && [exclude containsObject:path]) continue;   /* 正在导入，别动 */
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
        NSDate *mtime = attrs[NSFileModificationDate];
        if (olderThan > 0 && mtime && [now timeIntervalSinceDate:mtime] < olderThan) continue;
        if ([fm removeItemAtPath:path error:NULL]) {
            OPDebugIO(@"清理 Inbox：%@（%.1f MB）", name,
                      [attrs[NSFileSize] unsignedLongLongValue] / 1048576.0);
        }
    }
}

/* 处理中途被系统杀掉时，留下的是 .partial，不会被当成 IPA 列出。下次启动清掉。 */
static void OPCleanPartialOutputs(void)
{
    NSString *docs = OPDocumentsPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:docs error:NULL];
    for (NSString *name in items) {
        if (![name hasSuffix:@".partial"]) continue;
        if ([fm removeItemAtPath:[docs stringByAppendingPathComponent:name] error:NULL]) {
            OPDebugIO(@"清理未完成的输出：%@", name);
        }
    }
}

static void OPDebugSetEnabled(BOOL on)
{
    gOPDebugOn = on;
    [[NSUserDefaults standardUserDefaults] setBool:on forKey:@"OPDebugEnabled"];
    if (!on) return;

    if (gOPDebugStart == 0) gOPDebugStart = CFAbsoluteTimeGetCurrent();

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *path = OPDebugPath();
    NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
    if ([attrs[NSFileSize] unsignedLongLongValue] > 8 * 1024 * 1024) {
        [fm removeItemAtPath:[path stringByAppendingString:@".1"] error:NULL];
        [fm moveItemAtPath:path toPath:[path stringByAppendingString:@".1"] error:NULL];
    }

    NSDateFormatter *hdf = [[NSDateFormatter alloc] init];
    hdf.dateFormat = @"yyyy-MM-dd HH:mm:ss ZZZ";
    OPDebugAppendString([NSString stringWithFormat:@"\n===== session %@ =====\n%@\n",
                         [hdf stringFromDate:[NSDate date]], OPEnvironmentSummary()]);
    OPDebug(@"调试日志开启（等级 D/I/W/E，分类 app/ui/engine/io/sys）");
}

/* ------------------------------------------------------------------ */
/* Small helpers                                                       */
/* ------------------------------------------------------------------ */

static UILabel *OPLabel(NSString *text, UIFont *font, UIColor *color)
{
    UILabel *l = [[UILabel alloc] init];
    l.text = T(text);
    l.font = font;
    l.textColor = color;
    l.numberOfLines = 0;
    l.translatesAutoresizingMaskIntoConstraints = NO;
    if (@available(iOS 10.0, *)) l.adjustsFontForContentSizeCategory = YES;
    return l;
}

static void OPStrokePath(UIBezierPath *path, CGFloat width)
{
    path.lineWidth = width;
    [path stroke];
}

/* iOS 12 没有 SF Symbols：这里用 Core Graphics 画同义的矢量降级图标。 */
static UIImage *OPFallbackIconImage(NSString *symbol, CGFloat pt, UIColor *tint)
{
    CGFloat side = MAX(pt, 16.0);
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.opaque = NO;
    UIGraphicsImageRenderer *renderer =
        [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side) format:fmt];
    return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef gc = ctx.CGContext;
        CGFloat s = side / 24.0;
        [tint setStroke];
        [tint setFill];
        CGContextSetLineWidth(gc, MAX(1.2, 1.9 * s));
        CGContextSetLineCap(gc, kCGLineCapRound);
        CGContextSetLineJoin(gc, kCGLineJoinRound);

        if ([symbol isEqualToString:@"doc.fill"]) {
            UIBezierPath *p = [UIBezierPath bezierPath];
            [p moveToPoint:CGPointMake(6*s, 3*s)];
            [p addLineToPoint:CGPointMake(14*s, 3*s)];
            [p addLineToPoint:CGPointMake(19*s, 8*s)];
            [p addLineToPoint:CGPointMake(19*s, 21*s)];
            [p addLineToPoint:CGPointMake(6*s, 21*s)];
            [p closePath];
            [p fill];
            UIBezierPath *fold = [UIBezierPath bezierPath];
            [fold moveToPoint:CGPointMake(14*s, 3*s)];
            [fold addLineToPoint:CGPointMake(14*s, 8*s)];
            [fold addLineToPoint:CGPointMake(19*s, 8*s)];
            fold.lineWidth = MAX(1.0, 1.3*s);
            [[tint colorWithAlphaComponent:0.35] setStroke];
            OPStrokePath(fold, MAX(1.0, 1.3*s));
        } else if ([symbol isEqualToString:@"heart.fill"]) {
            UIBezierPath *p = [UIBezierPath bezierPath];
            [p moveToPoint:CGPointMake(12*s, 21*s)];
            [p addCurveToPoint:CGPointMake(3*s, 9*s)
                  controlPoint1:CGPointMake(8*s, 18*s)
                  controlPoint2:CGPointMake(3*s, 14*s)];
            [p addCurveToPoint:CGPointMake(12*s, 7*s)
                  controlPoint1:CGPointMake(3*s, 4*s)
                  controlPoint2:CGPointMake(9*s, 3*s)];
            [p addCurveToPoint:CGPointMake(21*s, 9*s)
                  controlPoint1:CGPointMake(15*s, 3*s)
                  controlPoint2:CGPointMake(21*s, 4*s)];
            [p addCurveToPoint:CGPointMake(12*s, 21*s)
                  controlPoint1:CGPointMake(21*s, 14*s)
                  controlPoint2:CGPointMake(16*s, 18*s)];
            [p closePath];
            [p fill];
        } else if ([symbol isEqualToString:@"square.and.arrow.down"] ||
                   [symbol isEqualToString:@"square.and.arrow.up"]) {
            BOOL down = [symbol hasSuffix:@"down"];
            UIBezierPath *tray = [UIBezierPath bezierPath];
            [tray moveToPoint:CGPointMake(4*s, 14*s)];
            [tray addLineToPoint:CGPointMake(4*s, 20*s)];
            [tray addLineToPoint:CGPointMake(20*s, 20*s)];
            [tray addLineToPoint:CGPointMake(20*s, 14*s)];
            OPStrokePath(tray, MAX(1.2, 1.9*s));
            UIBezierPath *arrow = [UIBezierPath bezierPath];
            if (down) {
                [arrow moveToPoint:CGPointMake(12*s, 4*s)];
                [arrow addLineToPoint:CGPointMake(12*s, 15*s)];
                [arrow moveToPoint:CGPointMake(8*s, 11*s)];
                [arrow addLineToPoint:CGPointMake(12*s, 15*s)];
                [arrow addLineToPoint:CGPointMake(16*s, 11*s)];
            } else {
                [arrow moveToPoint:CGPointMake(12*s, 18*s)];
                [arrow addLineToPoint:CGPointMake(12*s, 7*s)];
                [arrow moveToPoint:CGPointMake(8*s, 11*s)];
                [arrow addLineToPoint:CGPointMake(12*s, 7*s)];
                [arrow addLineToPoint:CGPointMake(16*s, 11*s)];
            }
            OPStrokePath(arrow, MAX(1.2, 1.9*s));
        } else if ([symbol isEqualToString:@"info.circle"]) {
            OPStrokePath([UIBezierPath bezierPathWithOvalInRect:CGRectMake(3*s, 3*s, 18*s, 18*s)],
                         MAX(1.2, 1.9*s));
            UIBezierPath *dot = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(11*s, 6*s, 2*s, 2*s)];
            [dot fill];
            UIBezierPath *line = [UIBezierPath bezierPath];
            [line moveToPoint:CGPointMake(12*s, 11*s)];
            [line addLineToPoint:CGPointMake(12*s, 17*s)];
            OPStrokePath(line, MAX(1.2, 1.9*s));
        } else if ([symbol isEqualToString:@"globe"]) {
            OPStrokePath([UIBezierPath bezierPathWithOvalInRect:CGRectMake(3*s, 3*s, 18*s, 18*s)],
                         MAX(1.2, 1.9*s));
            OPStrokePath([UIBezierPath bezierPathWithOvalInRect:CGRectMake(7*s, 3*s, 10*s, 18*s)],
                         MAX(1.2, 1.9*s));
            UIBezierPath *eq = [UIBezierPath bezierPath];
            [eq moveToPoint:CGPointMake(3*s, 12*s)];
            [eq addLineToPoint:CGPointMake(21*s, 12*s)];
            OPStrokePath(eq, MAX(1.2, 1.9*s));
        } else if ([symbol isEqualToString:@"trash"] || [symbol isEqualToString:@"trash.fill"]) {
            UIBezierPath *lid = [UIBezierPath bezierPath];
            [lid moveToPoint:CGPointMake(4*s, 7*s)];
            [lid addLineToPoint:CGPointMake(20*s, 7*s)];
            [lid moveToPoint:CGPointMake(9*s, 7*s)];
            [lid addLineToPoint:CGPointMake(10*s, 4*s)];
            [lid addLineToPoint:CGPointMake(14*s, 4*s)];
            [lid addLineToPoint:CGPointMake(15*s, 7*s)];
            OPStrokePath(lid, MAX(1.2, 1.9*s));
            UIBezierPath *body = [UIBezierPath bezierPath];
            [body moveToPoint:CGPointMake(6*s, 9*s)];
            [body addLineToPoint:CGPointMake(7*s, 21*s)];
            [body addLineToPoint:CGPointMake(17*s, 21*s)];
            [body addLineToPoint:CGPointMake(18*s, 9*s)];
            [body closePath];
            if ([symbol hasSuffix:@"fill"]) [body fill];
            else OPStrokePath(body, MAX(1.2, 1.9*s));
        } else if ([symbol isEqualToString:@"archivebox.fill"]) {
            UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:CGRectMake(3*s, 8*s, 18*s, 13*s)
                                                               cornerRadius:2*s];
            [box fill];
            UIBezierPath *seam = [UIBezierPath bezierPath];
            [seam moveToPoint:CGPointMake(3*s, 13*s)];
            [seam addLineToPoint:CGPointMake(21*s, 13*s)];
            [seam moveToPoint:CGPointMake(8*s, 8*s)];
            [seam addLineToPoint:CGPointMake(8*s, 5*s)];
            [seam addLineToPoint:CGPointMake(16*s, 5*s)];
            [seam addLineToPoint:CGPointMake(16*s, 8*s)];
            [[tint colorWithAlphaComponent:0.35] setStroke];
            OPStrokePath(seam, MAX(1.2, 1.9*s));
        } else if ([symbol isEqualToString:@"shippingbox.fill"]) {
            UIBezierPath *top = [UIBezierPath bezierPath];
            [top moveToPoint:CGPointMake(3*s, 8*s)];
            [top addLineToPoint:CGPointMake(12*s, 3*s)];
            [top addLineToPoint:CGPointMake(21*s, 8*s)];
            [top addLineToPoint:CGPointMake(12*s, 13*s)];
            [top closePath];
            UIBezierPath *left = [UIBezierPath bezierPath];
            [left moveToPoint:CGPointMake(3*s, 8*s)];
            [left addLineToPoint:CGPointMake(12*s, 13*s)];
            [left addLineToPoint:CGPointMake(12*s, 22*s)];
            [left addLineToPoint:CGPointMake(3*s, 17*s)];
            [left closePath];
            UIBezierPath *right = [UIBezierPath bezierPath];
            [right moveToPoint:CGPointMake(21*s, 8*s)];
            [right addLineToPoint:CGPointMake(12*s, 13*s)];
            [right addLineToPoint:CGPointMake(12*s, 22*s)];
            [right addLineToPoint:CGPointMake(21*s, 17*s)];
            [right closePath];
            [top fill];
            [[tint colorWithAlphaComponent:0.75] setFill];
            [left fill];
            [[tint colorWithAlphaComponent:0.55] setFill];
            [right fill];
        } else if ([symbol isEqualToString:@"slider.horizontal.3"]) {
            for (NSNumber *number in @[@6.0, @12.0, @18.0]) {
                CGFloat y = number.doubleValue;
                UIBezierPath *line = [UIBezierPath bezierPath];
                [line moveToPoint:CGPointMake(3*s, y*s)];
                [line addLineToPoint:CGPointMake(21*s, y*s)];
                OPStrokePath(line, MAX(1.2, 1.9*s));
            }
            NSArray<NSNumber *> *knobs = @[@9.0, @15.0, @7.0];
            for (NSUInteger i = 0; i < 3; i++) {
                CGFloat y = (i == 0 ? 6.0 : i == 1 ? 12.0 : 18.0);
                CGFloat x = knobs[i].doubleValue;
                [[UIBezierPath bezierPathWithOvalInRect:CGRectMake((x - 2.0)*s, (y - 2.0)*s, 4*s, 4*s)] fill];
            }
        } else if ([symbol isEqualToString:@"wand.and.stars"]) {
            UIBezierPath *wand = [UIBezierPath bezierPath];
            [wand moveToPoint:CGPointMake(4*s, 20*s)];
            [wand addLineToPoint:CGPointMake(16*s, 8*s)];
            OPStrokePath(wand, MAX(1.2, 1.9*s));
            for (NSValue *v in @[[NSValue valueWithCGPoint:CGPointMake(18, 4)],
                                 [NSValue valueWithCGPoint:CGPointMake(6, 5)],
                                 [NSValue valueWithCGPoint:CGPointMake(20, 15)]]) {
                CGPoint c = v.CGPointValue;
                UIBezierPath *star = [UIBezierPath bezierPath];
                [star moveToPoint:CGPointMake(c.x*s, (c.y - 2.5)*s)];
                [star addLineToPoint:CGPointMake((c.x + 1.5)*s, c.y*s)];
                [star addLineToPoint:CGPointMake(c.x*s, (c.y + 2.5)*s)];
                [star addLineToPoint:CGPointMake((c.x - 1.5)*s, c.y*s)];
                [star closePath];
                [star fill];
            }
        } else if ([symbol isEqualToString:@"ladybug.fill"]) {
            UIBezierPath *body = [UIBezierPath bezierPathWithOvalInRect:CGRectMake(5*s, 8*s, 14*s, 13*s)];
            [body fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(8*s, 3*s, 8*s, 6*s)] fill];
            CGContextSetBlendMode(gc, kCGBlendModeClear);
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(9*s, 11*s, 3*s, 3*s)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(13*s, 15*s, 3*s, 3*s)] fill];
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(12*s, 9*s, 3*s, 3*s)] fill];
            CGContextSetBlendMode(gc, kCGBlendModeNormal);
        } else {
            OPStrokePath([UIBezierPath bezierPathWithOvalInRect:CGRectMake(3*s, 3*s, 18*s, 18*s)],
                         MAX(1.2, 1.9*s));
            [[UIBezierPath bezierPathWithOvalInRect:CGRectMake(10*s, 10*s, 4*s, 4*s)] fill];
        }
    }];
}

static UIImage *OPIconImage(NSString *symbol, CGFloat pt, UIColor *tint)
{
    if (symbol.length == 0) return nil;
    if (getenv("OP_FALLBACK_ICONS")) return OPFallbackIconImage(symbol, pt, tint);
    if (@available(iOS 13.0, *)) {
        UIImageSymbolConfiguration *cfg =
            [UIImageSymbolConfiguration configurationWithPointSize:pt
                                                            weight:UIImageSymbolWeightSemibold];
        UIImage *img = [UIImage systemImageNamed:symbol withConfiguration:cfg];
        if (img) {
            UIImage *tinted = [img imageWithTintColor:tint
                                       renderingMode:UIImageRenderingModeAlwaysOriginal];
            return tinted ?: img;
        }
    }
    return OPFallbackIconImage(symbol, pt, tint);
}

/* 分区标题：iOS 13+ 用 SF Symbol；更早系统或缺失时使用矢量降级图标。 */
static UIImage *OPSectionIcon(NSString *symbol)
{
    CGFloat pt = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleHeadline]
                  scaledValueForValue:17.0];
    UIImage *tinted = OPIconImage(symbol, pt, OPAccentColor());
    if (!tinted) return nil;
    if (OPModernUIEnabled()) {
        CGFloat side = MAX(28.0, ceil(pt) + 14.0);
        UIGraphicsImageRenderer *renderer =
            [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(side, side)];
        return [renderer imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
            UIBezierPath *path =
                [UIBezierPath bezierPathWithRoundedRect:CGRectMake(0, 0, side, side)
                                               cornerRadius:side * 0.28];
            [[OPAccentColor() colorWithAlphaComponent:0.14] setFill];
            [path fill];
            [tinted drawInRect:CGRectMake((side - tinted.size.width) / 2.0,
                                          (side - tinted.size.height) / 2.0,
                                          tinted.size.width, tinted.size.height)];
        }];
    }
    return tinted;
}

static UILabel *OPHeader(NSString *symbol, NSString *numberedTitle)
{
    UILabel *l = OPLabel(numberedTitle, OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold), OPLabelColor());
    UIImage *icon = OPSectionIcon(symbol);
    NSString *title = T(numberedTitle);
    NSRange sep = [title rangeOfString:@" · "];
    if (sep.location != NSNotFound) title = [title substringFromIndex:NSMaxRange(sep)];
    l.accessibilityLabel = title;
    l.accessibilityTraits = UIAccessibilityTraitHeader;
    if (!icon) return l;

    NSTextAttachment *att = [[NSTextAttachment alloc] init];
    att.image = icon;
    CGFloat iconY = -2.5;
    if (OPModernUIEnabled()) iconY = -6.0;
    att.bounds = CGRectMake(0, iconY, icon.size.width, icon.size.height);

    NSMutableAttributedString *s = [[NSMutableAttributedString alloc]
        initWithAttributedString:[NSAttributedString attributedStringWithAttachment:att]];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:@"  "
        attributes:@{NSFontAttributeName: OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold),
                     NSForegroundColorAttributeName: OPLabelColor()}]];
    [s appendAttributedString:[[NSAttributedString alloc] initWithString:title
        attributes:@{NSFontAttributeName: OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold),
                     NSForegroundColorAttributeName: OPLabelColor()}]];
    l.attributedText = s;
    l.tag = 1001;   /* 标记为图标标题，避免被重新加编号 */
    return l;
}


static CGFloat OPCardInset(void)
{
    return 16.0;
}

static UIView *OPCard(UIView *content)
{
    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = OPCardBG();
    if (OPModernUIEnabled()) {
        card.layer.cornerRadius = 16.0;
        card.layer.borderWidth = OPIncreaseContrastEnabled() ? 1.0 : 0.5;
        card.layer.borderColor = [UIColor colorWithWhite:0.5 alpha:0.18].CGColor;
        card.layer.shadowColor = [UIColor blackColor].CGColor;
        card.layer.shadowOpacity = OPIncreaseContrastEnabled() ? 0.12f : 0.07f;
        card.layer.shadowRadius = 12.0;
        card.layer.shadowOffset = CGSizeMake(0, 4);
        card.layer.masksToBounds = NO;
    } else {
        card.layer.cornerRadius = 12.0;
    }
    if (@available(iOS 13.0, *)) card.layer.cornerCurve = @"continuous";
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [card addSubview:content];
    CGFloat inset = OPCardInset();
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:card.topAnchor constant:inset],
        [content.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:inset],
        [content.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-inset],
        [content.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-inset],
    ]];
    return card;
}

/* 给卡片内容底部加一个可伸缩的空白；正常布局下高度为 0，只有外部显式拉高卡片时才吸收空白。 */
static void OPAddCardFiller(UIStackView *box)
{
    UIView *last = box.arrangedSubviews.lastObject;
    if (last) [box setCustomSpacing:0.0 afterView:last];
    UIView *filler = [[UIView alloc] init];
    filler.translatesAutoresizingMaskIntoConstraints = NO;
    [filler setContentHuggingPriority:1.0 forAxis:UILayoutConstraintAxisVertical];
    [filler setContentCompressionResistancePriority:1.0 forAxis:UILayoutConstraintAxisVertical];
    [box addArrangedSubview:filler];
}

/* 宽屏双列：每一列是独立纵向 stack，卡片按自身内容取自然高度，不强制两列等高。 */
static UIView *OPColumnWithCards(NSArray<UIView *> *cards, CGFloat gap)
{
    UIStackView *column = [[UIStackView alloc] initWithArrangedSubviews:cards];
    column.axis = UILayoutConstraintAxisVertical;
    column.spacing = gap;
    column.alignment = UIStackViewAlignmentFill;
    column.distribution = UIStackViewDistributionFill;
    column.translatesAutoresizingMaskIntoConstraints = NO;
    return column;
}

static NSString *OPHumanSize(unsigned long long bytes)
{
    NSByteCountFormatter *f = [[NSByteCountFormatter alloc] init];
    f.countStyle = NSByteCountFormatterCountStyleFile;
    return [f stringFromByteCount:(long long)bytes];
}

/* 判断当前 App 是否是通过 TrollStore 安装的。
   依据：TrollStore 会在 App 的 bundle 容器目录旁放 _TrollStore / _TrollStoreLite 标记；
   同时 TrollStore 重签会把 team-identifier 设成 TROLLTROLL。两者任一命中即可。 */
static BOOL OPInstalledThroughTrollStore(void)
{
    static int cached = -1;
    if (cached != -1) return cached == 1;
    BOOL installed = NO;

    NSString *parent = [[[NSBundle mainBundle] bundlePath] stringByDeletingLastPathComponent];
    NSFileManager *fm = [NSFileManager defaultManager];
    if ([fm fileExistsAtPath:[parent stringByAppendingPathComponent:@"_TrollStore"]] ||
        [fm fileExistsAtPath:[parent stringByAppendingPathComponent:@"_TrollStoreLite"]]) {
        installed = YES;
    }

    if (!installed) {
        OPSecTaskRef task = SecTaskCreateFromSelf(NULL);
        if (task) {
            CFTypeRef team = SecTaskCopyValueForEntitlement(task, CFSTR("com.apple.developer.team-identifier"), NULL);
            if (team && CFGetTypeID(team) == CFStringGetTypeID() &&
                [(__bridge NSString *)team isEqualToString:@"TROLLTROLL"]) {
                installed = YES;
            }
            if (team) CFRelease(team);
            CFRelease((CFTypeRef)task);
        }
    }
    cached = installed ? 1 : 0;
    return installed;
}

/* 下载更新包后做基本校验：是 IPA、包含 Info.plist、版本与远端 tag 一致。 */
static NSString *OPNormalizeSHA256(NSString *digest);
static NSString *OPSHA256File(NSString *path);

static NSString *OPValidateUpdateIPA(NSString *path, NSString *expectedVersion,
                                     NSString *expectedSHA256)
{
    char err[512] = {0};
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    if (zip_open(&zr, path.fileSystemRepresentation, err, sizeof(err)) != 0) {
        return OPF(@"不是有效的 IPA/ZIP：%s", err);
    }
    long plistIdx = -1;
    for (size_t i = 0; i < zr.n; i++) {
        const char *n = zr.ents[i].name;
        size_t l = strlen(n);
        if (l > 15 && strncmp(n, "Payload/", 8) == 0 && strcmp(n + l - 15, ".app/Info.plist") == 0) {
            plistIdx = (long)i;
            break;
        }
    }
    if (plistIdx < 0) {
        zip_close(&zr);
        return T(@"这个包里找不到 Payload/*.app/Info.plist");
    }
    NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_update_info.plist"];
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:NULL];
    if (zip_extract(&zr, (size_t)plistIdx, tmp.fileSystemRepresentation, err, sizeof(err)) != 0) {
        zip_close(&zr);
        [[NSFileManager defaultManager] removeItemAtPath:tmp error:NULL];
        return OPF(@"读取 Info.plist 失败：%s", err);
    }
    zip_close(&zr);
    NSData *d = [NSData dataWithContentsOfFile:tmp];
    [[NSFileManager defaultManager] removeItemAtPath:tmp error:NULL];
    NSDictionary *info = nil;
    if (d) {
        info = [NSPropertyListSerialization propertyListWithData:d options:0 format:NULL error:NULL];
    }
    if (![info isKindOfClass:[NSDictionary class]]) return T(@"读取 Info.plist 失败");
    NSString *ver = info[@"CFBundleShortVersionString"];
    NSString *want = expectedVersion ?: @"";
    if ([want hasPrefix:@"v"] || [want hasPrefix:@"V"]) want = [want substringFromIndex:1];
    if (want.length && (![ver isKindOfClass:[NSString class]] || ![ver isEqualToString:want])) {
        return OPF(@"更新包版本不对：%@（需要 %@）", ver ?: @"?", want);
    }
    NSString *normalized = OPNormalizeSHA256(expectedSHA256);
    if (normalized.length == 0) {
        return T(@"更新包 SHA-256 校验失败（文件可能不完整或来源不正确）");
    }
    NSString *actual = OPSHA256File(path);
    if (actual.length == 0 || ![actual isEqualToString:normalized]) {
        return T(@"更新包 SHA-256 校验失败（文件可能不完整或来源不正确）");
    }
    return nil;
}

static NSURL *OPTrollStoreInstallURL(NSString *locator)
{
    NSURLComponents *comp = [NSURLComponents componentsWithString:@"apple-magnifier://install"];
    comp.queryItems = @[[NSURLQueryItem queryItemWithName:@"url" value:locator]];
    return comp.URL;
}

/* The three dylibs shipped inside the app bundle (Dylibs/). */
static NSArray<NSString *> *OPDylibPaths(void)
{
    static NSArray<NSString *> *cached = nil;
    if (cached) return cached;

    NSMutableArray *out = [NSMutableArray array];
    NSArray *names = @[@"HyniSign", @"libhynisloader", @"HyniSwizzleFPS"];
    NSString *dir = [[[NSBundle mainBundle] bundlePath] stringByAppendingPathComponent:@"Dylibs"];
    for (NSString *base in names) {
        NSString *p = [dir stringByAppendingPathComponent:[base stringByAppendingString:@".dylib"]];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) [out addObject:p];
    }
    cached = out;
    return cached;
}

static NSArray<NSString *> *OPHynisLoaderPaths(void)
{
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *p in OPDylibPaths()) {
        if ([p.lastPathComponent isEqualToString:@"libhynisloader.dylib"]) [out addObject:p];
    }
    return out;
}

/* ------------------------------------------------------------------ */
/* Patching engine                                                     */
/* ------------------------------------------------------------------ */

@protocol OPEngineDelegate <NSObject>
- (void)engineLog:(NSString *)line;
- (void)engineProgress:(float)progress status:(NSString *)status;
@end

static NSString *OPProductSuffix(BOOL removeOreUI, BOOL injecting)
{
    if (removeOreUI) return injecting ? @"_No_oreui_all" : @"_No_oreui";
    return injecting ? @"_shader" : @"_repack";
}

static NSString *OPProductKind(NSString *name)
{
    if (![name.pathExtension.lowercaseString isEqualToString:@"ipa"]) return nil;
    NSString *stem = name.stringByDeletingPathExtension;
    NSRange split = [stem rangeOfString:@"_" options:NSBackwardsSearch];
    if (split.location != NSNotFound) {
        NSString *number = [stem substringFromIndex:NSMaxRange(split)];
        NSCharacterSet *digits = [NSCharacterSet characterSetWithCharactersInString:@"0123456789"];
        if (![number hasPrefix:@"0"] && number.integerValue >= 2 && number.integerValue <= INT_MAX &&
            [number rangeOfCharacterFromSet:digits.invertedSet].location == NSNotFound) {
            stem = [stem substringToIndex:split.location];
        }
    }
    for (int flags = 0; flags < 4; flags++) {
        NSString *suffix = OPProductSuffix(flags & 2, flags & 1);
        if ([stem hasSuffix:suffix]) return suffix;
    }
    return nil;
}

@interface OPEngine : NSObject
@property (nonatomic, copy) NSString *cliDestination;
@property (nonatomic, assign) BOOL pendingShaderExport;
@property (nonatomic, weak) id<OPEngineDelegate> delegate;
@property (nonatomic, strong) NSMutableArray<NSString *> *extensionPlists;
@property (nonatomic, copy) NSString *workBinary;
@property (nonatomic, copy) NSString *workPlist;
@property (nonatomic, assign) BOOL cancelled;
@property (nonatomic, assign) float zipProgressStart;
@property (nonatomic, assign) float zipProgressEnd;
@property (nonatomic, assign) float zipProgressLast;
@property (nonatomic, copy) NSString *zipProgressStatus;
@property (nonatomic, assign) int compressionLevel;
- (NSString *)patchIPA:(NSString *)srcPath dylibs:(NSArray<NSString *> *)dylibPaths
                bundleID:(NSString *)newBundleID error:(NSString **)errorOut;
- (NSString *)patchIPA:(NSString *)srcPath dylibs:(NSArray<NSString *> *)dylibPaths
                bundleID:(NSString *)newBundleID removeOreUI:(BOOL)removeOreUI
                  error:(NSString **)errorOut;
- (NSDictionary *)inspectIPA:(NSString *)srcPath error:(NSString **)errorOut;
- (void)zipProgress:(uint64_t)done total:(uint64_t)total;
@end

typedef struct {
    float extractEnd;
    float analyzeEnd;
    float preCopyEnd;
    float binaryEnd;
    float copyEnd;
    float addEnd;
    double tExtract, tAnalyze, tPreCopy, tBinary, tPostCopy, tAdd, tVerify;
} OPProgressPlan;

/* 让进度条尽量按“实际耗时”推进。以前固定把重写阶段的 84% 分给主程序，
   但大包里复制普通 entry 往往比压缩主程序更慢，ETA 会因此严重偏小。 */
static OPProgressPlan OPMakeProgressPlan(unsigned long long binCsize,
                                         unsigned long long binUsize,
                                         unsigned long long preCopyBytes,
                                         unsigned long long postCopyBytes,
                                         NSUInteger dylibCount,
                                         int compressionLevel)
{
    const double MB = 1048576.0;
    int level = compressionLevel;
    if (level < 1 || level > 9) level = 6;
    double compSpeed = level == 1 ? 55.0 : (level >= 9 ? 24.0 : 32.0);

    OPProgressPlan plan;
    plan.tExtract = MAX(0.30, (double)binCsize / MB / 60.0);
    plan.tAnalyze = 1.85;
    plan.tBinary = MAX(0.30, (double)binUsize / MB / compSpeed);
    plan.tPreCopy = (double)preCopyBytes / MB / 175.0;
    plan.tPostCopy = (double)postCopyBytes / MB / 175.0;
    plan.tAdd = dylibCount ? 0.10 + 0.07 * (double)dylibCount : 0.0;
    plan.tVerify = 0.90;

    double total = plan.tExtract + plan.tAnalyze + plan.tPreCopy + plan.tBinary +
                   plan.tPostCopy + plan.tAdd + plan.tVerify;
    if (total < 0.5) total = 0.5;
    const double start = 0.02, span = 0.98;
    plan.extractEnd = (float)(start + span * plan.tExtract / total);
    plan.analyzeEnd = (float)(start + span * (plan.tExtract + plan.tAnalyze) / total);
    plan.preCopyEnd = (float)(start + span * (plan.tExtract + plan.tAnalyze + plan.tPreCopy) / total);
    plan.binaryEnd = (float)(start + span * (plan.tExtract + plan.tAnalyze + plan.tPreCopy + plan.tBinary) / total);
    plan.copyEnd = (float)(start + span *
        (plan.tExtract + plan.tAnalyze + plan.tPreCopy + plan.tBinary + plan.tPostCopy) / total);
    plan.addEnd = (float)(start + span *
        (plan.tExtract + plan.tAnalyze + plan.tPreCopy + plan.tBinary + plan.tPostCopy + plan.tAdd) / total);
    return plan;
}

static int OPZipProgressCallback(void *ctx, uint64_t done, uint64_t total)
{
    if (OPCancelRequested()) return 1;
    OPEngine *eng = (__bridge OPEngine *)ctx;
    [eng zipProgress:done total:total];
    return 0;
}

@implementation OPEngine

- (void)zipProgress:(uint64_t)done total:(uint64_t)total
{
    if (total == 0) return;
    double frac = (double)done / (double)total;
    if (frac < 0.0) frac = 0.0;
    if (frac > 1.0) frac = 1.0;
    float p = self.zipProgressStart + (self.zipProgressEnd - self.zipProgressStart) * (float)frac;
    if (p <= self.zipProgressLast) return;
    if (self.zipProgressLast >= 0.0f && p - self.zipProgressLast < 0.001f) return;
    self.zipProgressLast = p;
    [self progress:p status:self.zipProgressStatus];
}

- (void)logLine:(NSString *)line
{
    id<OPEngineDelegate> d = self.delegate;
    if (d && [d respondsToSelector:@selector(engineLog:)]) [d engineLog:line];
}

- (void)progress:(float)p status:(NSString *)s
{
    if (self.pendingShaderExport) p = MIN(p, 0.99f);
    id<OPEngineDelegate> d = self.delegate;
    if (d && [d respondsToSelector:@selector(engineProgress:status:)]) [d engineProgress:p status:s];
}

- (void)cleanupWorkFiles
{
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *path in self.extensionPlists) [fm removeItemAtPath:path error:NULL];
    self.extensionPlists = nil;
    if (self.workBinary) { [fm removeItemAtPath:self.workBinary error:NULL]; self.workBinary = nil; }
    if (self.workPlist)  { [fm removeItemAtPath:self.workPlist error:NULL];  self.workPlist = nil; }
}

- (NSString *)fail:(NSString *)msg error:(NSString **)errorOut
{
    [self cleanupWorkFiles];
    if (errorOut) *errorOut = msg;
    return nil;
}

- (BOOL)abortIfCancelledWithReader:(zip_reader *)zr
                            writer:(zip_writer *)zw
                        writerOpen:(BOOL)writerOpen
                        tempOutput:(NSString *)tmpOut
                          errorOut:(NSString **)errorOut
{
    if (!OPCancelRequested()) return NO;
    if (writerOpen && zw) zw_abort(zw);
    if (zr) zip_close(zr);
    if (tmpOut) [[NSFileManager defaultManager] removeItemAtPath:tmpOut error:NULL];
    self.cancelled = YES;
    [self fail:T(@"已取消") error:errorOut];
    return YES;
}

- (NSString *)patchIPA:(NSString *)srcPath dylibs:(NSArray<NSString *> *)dylibPaths
                bundleID:(NSString *)newBundleID error:(NSString **)errorOut
{
    return [self patchIPA:srcPath dylibs:dylibPaths bundleID:newBundleID
               removeOreUI:YES error:errorOut];
}

- (NSString *)patchIPA:(NSString *)srcPath dylibs:(NSArray<NSString *> *)dylibPaths
                bundleID:(NSString *)newBundleID removeOreUI:(BOOL)removeOreUI
                  error:(NSString **)errorOut
{
    char err[512] = {0};
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    NSString *outPath = nil;
    NSString *tmpOutPath = nil;
    zip_writer zw;
    memset(&zw, 0, sizeof(zw));
    BOOL writerOpen = NO;
    self.cancelled = NO;

    CFAbsoluteTime tAll = CFAbsoluteTimeGetCurrent();
    CFAbsoluteTime tStage = tAll;
    NSDictionary *srcAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:srcPath error:NULL];
    unsigned long long srcSize = [srcAttrs[NSFileSize] unsignedLongLongValue];
    NSString *modeText = removeOreUI
        ? (dylibPaths.count ? T(@"去 OreUI + 注入") : T(@"仅去 OreUI"))
        : (dylibPaths.count ? T(@"仅光影") : T(@"仅重打包"));
    OPDebugEng(@"==== 开始处理 %@ · %.1f MB · 模式=%@ · 包名=%@ · 磁盘可用 %.1f GB · 进程 %.0f MB",
               srcPath.lastPathComponent, srcSize / 1048576.0,
               modeText,
               newBundleID.length ? newBundleID : @"(原包名)",
               OPFreeDiskBytes() / 1073741824.0, OPResidentMB());

    [self progress:0.02f status:T(@"打开 IPA…")];
    [self logLine:OPF(@"源文件：%@", srcPath.lastPathComponent)];

    if (zip_open(&zr, srcPath.fileSystemRepresentation, err, sizeof(err)) != 0) {
        OPDebugErr(@"zip_open 失败：%s", err);
        return [self fail:OPF(@"不是有效的 IPA/ZIP：%s", err) error:errorOut];
    }
    OPDebugEng(@"zip 打开：%zu entry, cd 解析完成，用时 %.0f ms", zr.n,
               (CFAbsoluteTimeGetCurrent() - tStage) * 1000.0);
    tStage = CFAbsoluteTimeGetCurrent();

    /* 1. Info.plist -> CFBundleExecutable */
    long plistIdx = -1;
    for (size_t i = 0; i < zr.n; i++) {
        const char *n = zr.ents[i].name;
        size_t l = strlen(n);
        if (l > 15 && strncmp(n, "Payload/", 8) == 0 && strcmp(n + l - 15, ".app/Info.plist") == 0) {
            plistIdx = (long)i;
            break;
        }
    }
    if (plistIdx < 0) {
        zip_close(&zr);
        return [self fail:T(@"这个包里找不到 Payload/*.app/Info.plist") error:errorOut];
    }

    NSString *appDir = [NSString stringWithUTF8String:zr.ents[plistIdx].name];
    appDir = [appDir stringByDeletingLastPathComponent];

    NSString *workID = NSUUID.UUID.UUIDString;
    self.workPlist = [NSTemporaryDirectory() stringByAppendingPathComponent:[workID stringByAppendingString:@".plist"]];
    [[NSFileManager defaultManager] removeItemAtPath:self.workPlist error:NULL];
    if (zip_extract(&zr, (size_t)plistIdx, self.workPlist.fileSystemRepresentation, err, sizeof(err)) != 0) {
        zip_close(&zr);
        return [self fail:OPF(@"读取 Info.plist 失败：%s", err) error:errorOut];
    }

    NSDictionary *info = nil;
    NSData *plistData = [NSData dataWithContentsOfFile:self.workPlist];
    if (plistData) {
        info = [NSPropertyListSerialization propertyListWithData:plistData
                                                         options:0
                                                          format:NULL
                                                           error:NULL];
    }
    NSString *exeName = info[@"CFBundleExecutable"];
    NSString *version = info[@"CFBundleShortVersionString"];
    NSString *build   = info[@"CFBundleVersion"];
    NSString *bundleId = info[@"CFBundleIdentifier"];
    if (![exeName isKindOfClass:[NSString class]] || exeName.length == 0) exeName = @"minecraftpe";

    NSString *binEntryName = [appDir stringByAppendingPathComponent:exeName];
    long binIdx = zip_find(&zr, binEntryName.UTF8String);
    if (binIdx < 0) {
        NSString *suffix = OPF(@"/%@", exeName);
        binIdx = zip_find_suffix(&zr, suffix.UTF8String);
    }
    if (binIdx < 0) {
        zip_close(&zr);
        return [self fail:OPF(@"找不到可执行文件 %@", exeName) error:errorOut];
    }

    /* 先算磁盘：源包 + 解出来的主程序 + 64 MB 余量，不够就明确报错，别写到一半撑爆。 */
    unsigned long long binUsize = zr.ents[binIdx].usize;
    unsigned long long freeBytes = OPFreeDiskBytes();
    unsigned long long needBytes = srcSize + binUsize + 64ULL * 1024ULL * 1024ULL;
    OPDebugEng(@"空间检查：需要 %.2f GB，可用 %.2f GB（主程序 %.2f GB）",
               needBytes / 1073741824.0, freeBytes / 1073741824.0, binUsize / 1073741824.0);
    if (freeBytes < needBytes) {
        zip_close(&zr);
        return [self fail:OPF(@"磁盘空间不足：至少需要 %.1f GB，当前可用 %.1f GB",
                              needBytes / 1073741824.0, freeBytes / 1073741824.0)
                    error:errorOut];
    }

    NSMutableDictionary<NSString *, NSString *> *replacedPlists = [NSMutableDictionary dictionary];
    BOOL renameBundle = (newBundleID.length > 0 && ![newBundleID isEqualToString:bundleId ?: @""]);
    if (renameBundle) {
        if (![newBundleID containsString:@"."]) {
            zip_close(&zr);
            return [self fail:T(@"包名要像 com.example.minecraft 这样，至少包含一个点") error:errorOut];
        }
        NSMutableDictionary *mutable = [info mutableCopy];
        mutable[@"CFBundleIdentifier"] = newBundleID;
        NSData *out = [NSPropertyListSerialization dataWithPropertyList:mutable
                                                                 format:NSPropertyListBinaryFormat_v1_0
                                                                options:0
                                                                  error:NULL];
        if (!out || ![out writeToFile:self.workPlist atomically:YES]) {
            zip_close(&zr);
            return [self fail:T(@"写入新的 Info.plist 失败") error:errorOut];
        }
        replacedPlists[[NSString stringWithUTF8String:zr.ents[plistIdx].name]] = self.workPlist;
        [self logLine:OPF(@"包名：%@ → %@", bundleId ?: @"?", newBundleID)];

        // 扩展（.appex）也要跟着改，否则会被当成原 App 的一部分
        NSString *pluginPrefix = [appDir stringByAppendingString:@"/PlugIns/"];
        self.extensionPlists = [NSMutableArray array];
        int extIndex = 0;
        for (size_t i = 0; i < zr.n; i++) {
            NSString *n = [NSString stringWithUTF8String:zr.ents[i].name];
            if (![n hasPrefix:pluginPrefix] || ![n hasSuffix:@"/Info.plist"]) continue;
            NSString *tmp = [NSTemporaryDirectory() stringByAppendingPathComponent:
                             [NSString stringWithFormat:@"op_ext_%@_%d.plist", workID, extIndex++]];
            [self.extensionPlists addObject:tmp];
            if (zip_extract(&zr, i, tmp.fileSystemRepresentation, err, sizeof(err)) != 0) continue;
            NSData *d = [NSData dataWithContentsOfFile:tmp];
            id parsed = d ? [NSPropertyListSerialization propertyListWithData:d
                                                                     options:NSPropertyListMutableContainers
                                                                      format:NULL
                                                                       error:NULL] : nil;
            if (![parsed isKindOfClass:[NSDictionary class]]) continue;
            NSMutableDictionary *ei = [parsed mutableCopy];
            NSString *oldID = ei[@"CFBundleIdentifier"] ?: @"";
            NSString *leaf = oldID.lastPathComponent.length ? oldID.lastPathComponent : @"ext";
            ei[@"CFBundleIdentifier"] = [NSString stringWithFormat:@"%@.%@", newBundleID, leaf];
            NSData *nd = [NSPropertyListSerialization dataWithPropertyList:ei format:NSPropertyListBinaryFormat_v1_0 options:0 error:NULL];
            if (nd && [nd writeToFile:tmp atomically:YES]) replacedPlists[n] = tmp;
        }
    }

    BOOL injecting = (dylibPaths.count > 0);
    NSMutableSet<NSString *> *injectedNames = [NSMutableSet set];
    if (injecting) {
        for (NSString *p in dylibPaths) {
            [injectedNames addObject:[appDir stringByAppendingPathComponent:p.lastPathComponent]];
        }
    }
    unsigned long long preCopyBytes = 0;
    unsigned long long postCopyBytes = 0;
    for (size_t i = 0; i < zr.n; i++) {
        if ((long)i == binIdx) continue;
        NSString *entryName = [NSString stringWithUTF8String:zr.ents[i].name];
        if (injecting && [injectedNames containsObject:entryName]) continue;
        if ((long)i < binIdx) preCopyBytes += zr.ents[i].csize;
        else postCopyBytes += zr.ents[i].csize;
    }
    OPProgressPlan plan = OPMakeProgressPlan(zr.ents[binIdx].csize, zr.ents[binIdx].usize,
                                             preCopyBytes, postCopyBytes,
                                             injecting ? dylibPaths.count : 0,
                                             self.compressionLevel);
    OPDebugEng(@"阶段估算：解开 %.1fs · 分析/注入 %.1fs · 重写主程序 %.1fs · 复制 entry %.1fs · 校验 %.1fs",
               plan.tExtract, plan.tAnalyze, plan.tBinary,
               plan.tPreCopy + plan.tPostCopy, plan.tVerify);

    [self logLine:OPF(@"应用：%@", bundleId ?: @"?")];
    [self logLine:OPF(@"版本：%@ (%@)", version ?: @"?", build ?: @"?")];
    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                              tempOutput:nil errorOut:errorOut]) return nil;
    [self progress:0.02f status:T(@"解开主程序…")];

    /* 2. extract the big binary to a temp file */
    self.workBinary = [NSTemporaryDirectory() stringByAppendingPathComponent:[workID stringByAppendingString:@".bin"]];
    [[NSFileManager defaultManager] removeItemAtPath:self.workBinary error:NULL];
    CFAbsoluteTime tExtract = CFAbsoluteTimeGetCurrent();
    OPDebugEng(@"主程序 entry=%@ csize=%.1f MB usize=%.1f MB method=%u",
               binEntryName, zr.ents[binIdx].csize / 1048576.0,
               zr.ents[binIdx].usize / 1048576.0, zr.ents[binIdx].method);
    self.zipProgressStart = 0.02f;
    self.zipProgressEnd = plan.extractEnd;
    self.zipProgressLast = -1.0f;
    self.zipProgressStatus = T(@"解开主程序…");
    if (zip_extract_ex(&zr, (size_t)binIdx, self.workBinary.fileSystemRepresentation,
                       OPZipProgressCallback, (__bridge void *)self, err, sizeof(err)) != 0) {
        self.zipProgressStatus = nil;
        if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                                  tempOutput:nil errorOut:errorOut]) return nil;
        zip_close(&zr);
        return [self fail:OPF(@"解开主程序失败：%s", err) error:errorOut];
    }
    self.zipProgressStatus = nil;
    [self progress:plan.extractEnd status:T(@"解开主程序…")];
    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                              tempOutput:nil errorOut:errorOut]) return nil;

    /* 3. locate + patch (optional) */
    uint64_t oreuiPatchOffset = 0;
    if (removeOreUI) {
        [self progress:plan.extractEnd status:T(@"分析 Mach-O…")];
        mo_t mo;
        int mfd = -1;
        mo_cand cand;
        memset(&cand, 0, sizeof(cand));
        if (mo_open(&mo, self.workBinary.fileSystemRepresentation, &mfd, err, sizeof(err)) != 0) {
            zip_close(&zr);
            return [self fail:OPF(@"Mach-O 解析失败：%s", err) error:errorOut];
        }

        if (mo_locate(&mo, &cand, err, sizeof(err)) != 0) {
            mo_close(&mo, mfd);
            zip_close(&zr);
            return [self fail:OPF(@"定位失败：%s", err) error:errorOut];
        }

        if (cand.patched) {
            mo_close(&mo, mfd);
            zip_close(&zr);
            return [self fail:T(@"这个 IPA 已经去过 OreUI 了，无需重复处理") error:errorOut];
        }

        OPDebugEng(@"解包完成，用时 %.1f s", (CFAbsoluteTimeGetCurrent() - tExtract));
        OPDebugEng(@"定位命中 %s offset=0x%08llX score=%d（函数起点 %zu 个）",
                   cand.method, (unsigned long long)cand.off, cand.score, mo.nstarts);
        [self logLine:OPF(@"定位方式：%s", cand.method)];
        [self logLine:OPF(@"函数偏移：0x%08llX  score=%d",
                  (unsigned long long)cand.off, cand.score)];
        [self logLine:OPF(@"特征：%s", cand.why)];

        if (cand.off + 8 > mo.len) {
            mo_close(&mo, mfd);
            zip_close(&zr);
            return [self fail:OPF(@"写入补丁失败：%s", "offset out of range") error:errorOut];
        }
        memcpy((void *)(mo.mm + cand.off), kPatchBytes, 8);
        oreuiPatchOffset = cand.off;
        OPDebugEng(@"补丁已写入 8 字节 @0x%08llX", (unsigned long long)cand.off);
        mo_close(&mo, mfd);
    } else {
        OPDebugEng(@"解包完成，用时 %.1f s（未执行 OreUI 补丁）",
                   (CFAbsoluteTimeGetCurrent() - tExtract));
    }
    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                              tempOutput:nil errorOut:errorOut]) return nil;

    /* 3.5 inject dylibs (optional) */
    NSMutableArray<NSString *> *linkNames = [NSMutableArray array];
    if (injecting) {
        float injectProgress = plan.extractEnd + (plan.analyzeEnd - plan.extractEnd) * 0.85f;
        [self progress:injectProgress status:T(@"注入 dylib…")];
        char derr[512] = {0};
        long freeSpace = inject_free_header_space(self.workBinary.fileSystemRepresentation, derr, sizeof(derr));
        [self logLine:OPF(@"头部空闲空间：%ld 字节", freeSpace)];

        const char *names[8];
        int n = 0;
        for (NSString *p in dylibPaths) {
            NSString *link = OPF(@"@executable_path/%@", p.lastPathComponent);
            [linkNames addObject:link];
            if (n < 8) names[n++] = link.UTF8String;
        }
        if (inject_add_dylibs(self.workBinary.fileSystemRepresentation, names, n, derr, sizeof(derr)) != 0) {
            zip_close(&zr);
            return [self fail:OPF(@"注入失败：%s", derr) error:errorOut];
        }
        for (NSString *link in linkNames) {
            [self logLine:OPF(@"+ %@", link)];
        }
        OPDebugEng(@"注入完成：%lu 条 LC_LOAD_DYLIB（头部空闲 %ld 字节）",
                   (unsigned long)linkNames.count, freeSpace);
    }

    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                              tempOutput:nil errorOut:errorOut]) return nil;
    [self progress:plan.analyzeEnd status:T(@"重写打包…")];

    /* 4. output name */
    NSString *stem = [srcPath.lastPathComponent stringByDeletingPathExtension];
    NSString *dir = [srcPath stringByDeletingLastPathComponent];
    NSString *suffix = OPProductSuffix(removeOreUI, injecting);
    outPath = self.cliDestination;
    if (!outPath) {
        outPath = [dir stringByAppendingPathComponent:OPF(@"%@%@.ipa", stem, suffix)];
        int n = 2;
        while ([[NSFileManager defaultManager] fileExistsAtPath:outPath]) {
            if (n < 2) {
                zip_close(&zr);
                return [self fail:T(@"无法创建输出文件") error:errorOut];
            }
            outPath = [dir stringByAppendingPathComponent:OPF(@"%@%@_%d.ipa", stem, suffix, n)];
            n = n == INT_MAX ? 0 : n + 1;
        }
    }
    // 独立临时名，避免清理同名旧文件；在目标目录内原子发布。
    tmpOutPath = [outPath.stringByDeletingLastPathComponent stringByAppendingPathComponent:
                  [NSUUID.UUID.UUIDString stringByAppendingString:@".partial"]];

    OPDebugEng(@"输出 → %@", outPath.lastPathComponent);
    if (zw_open(&zw, tmpOutPath.fileSystemRepresentation, err, sizeof(err)) != 0) {
        zip_close(&zr);
        [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
        return [self fail:OPF(@"无法创建输出文件：%s", err) error:errorOut];
    }
    writerOpen = YES;
    zw_set_compression(&zw, self.compressionLevel);
    size_t cdReserve = 0;
    for (size_t i = 0; i < zr.n; i++) cdReserve += 46 + strlen(zr.ents[i].name) + 32;
    zw_reserve_central(&zw, cdReserve);

    /* 5. rewrite every entry, replacing the binary */
    size_t total = zr.n;
    self.zipProgressStart = plan.analyzeEnd;
    self.zipProgressEnd = plan.preCopyEnd;
    self.zipProgressLast = -1.0f;
    self.zipProgressStatus = T(@"重写打包…");
    zw_set_copy_progress(&zw, OPZipProgressCallback, (__bridge void *)self, 0, preCopyBytes);
    for (size_t i = 0; i < total; i++) {
        if (i % 64 == 0 &&
            [self abortIfCancelledWithReader:&zr writer:&zw writerOpen:writerOpen
                                  tempOutput:tmpOutPath errorOut:errorOut]) return nil;
        if (injecting) {
            NSString *entryName = [NSString stringWithUTF8String:zr.ents[i].name];
            if ([injectedNames containsObject:entryName]) continue;   /* 旧版本同名 dylib：跳过，稍后用新的覆盖 */
        }
        if (i != (size_t)binIdx) {
            self.zipProgressStatus = OPF(@"重写打包 %zu / %zu", i, total);
        }
        NSString *patchPlistPath = replacedPlists[[NSString stringWithUTF8String:zr.ents[i].name]];
        int rc;
        if (i == (size_t)binIdx) {
            zw_set_copy_progress(&zw, NULL, NULL, 0, 0);
            [self progress:plan.preCopyEnd status:T(@"重写打包…")];
            self.zipProgressStart = plan.preCopyEnd;
            self.zipProgressEnd = plan.binaryEnd;
            self.zipProgressLast = -1.0f;
            self.zipProgressStatus = T(@"重写打包…");
            zw_set_progress(&zw, OPZipProgressCallback, (__bridge void *)self);
            rc = zw_replace_entry(&zw, &zr, i, self.workBinary.fileSystemRepresentation, err, sizeof(err));
            zw_set_progress(&zw, NULL, NULL);
            self.zipProgressStatus = nil;
            if (rc == 0) {
                [self progress:plan.binaryEnd status:T(@"重写打包…")];
                self.zipProgressStart = plan.binaryEnd;
                self.zipProgressEnd = plan.copyEnd;
                self.zipProgressLast = -1.0f;
                self.zipProgressStatus = T(@"重写打包…");
                zw_set_copy_progress(&zw, OPZipProgressCallback, (__bridge void *)self,
                                     0, postCopyBytes);
            }
        } else if (patchPlistPath) {
            rc = zw_replace_entry(&zw, &zr, i, patchPlistPath.fileSystemRepresentation, err, sizeof(err));
        } else {
            rc = zw_copy_entry(&zw, &zr, i, err, sizeof(err));
        }
        if (rc != 0) {
            if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:writerOpen
                                      tempOutput:tmpOutPath errorOut:errorOut]) return nil;
            zw_abort(&zw);
            writerOpen = NO;
            zip_close(&zr);
            [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
            return [self fail:OPF(@"写入第 %zu 项失败：%s", i, err) error:errorOut];
        }
    }

    zw_set_copy_progress(&zw, NULL, NULL, 0, 0);
    [self progress:plan.copyEnd status:T(@"重写打包…")];
    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:writerOpen
                              tempOutput:tmpOutPath errorOut:errorOut]) return nil;
    NSUInteger dylibDone = 0;
    for (NSString *p in dylibPaths) {
        NSString *zipName = [appDir stringByAppendingPathComponent:p.lastPathComponent];
        float pAdd = plan.copyEnd + (plan.addEnd - plan.copyEnd) *
            (dylibPaths.count ? (float)dylibDone / (float)dylibPaths.count : 1.0f);
        [self progress:pAdd status:OPF(@"打包 %@", p.lastPathComponent)];
        if (zw_add_file(&zw, zipName.UTF8String, p.fileSystemRepresentation, 0755,
                        err, sizeof(err)) != 0) {
            zw_abort(&zw);
            writerOpen = NO;
            zip_close(&zr);
            [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
            return [self fail:OPF(@"加入 %@ 失败：%s", p.lastPathComponent, err)
                        error:errorOut];
        }
        [self logLine:OPF(@"加入 %@（%llu 字节）", p.lastPathComponent,
                  [[[NSFileManager defaultManager] attributesOfItemAtPath:p error:NULL][NSFileSize] unsignedLongLongValue])];
        dylibDone++;
    }
    [self progress:plan.addEnd status:T(@"重写打包…")];

    OPDebugEng(@"重写完 %u entry，用时 %.1f s", zw.count, (CFAbsoluteTimeGetCurrent() - tStage));
    if (zw_finish(&zw, err, sizeof(err)) != 0) {
        zw_abort(&zw);
        writerOpen = NO;
        zip_close(&zr);
        [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
        return [self fail:OPF(@"收尾失败：%s", err) error:errorOut];
    }
    zw_abort(&zw);
    writerOpen = NO;
    if ([self abortIfCancelledWithReader:&zr writer:&zw writerOpen:NO
                              tempOutput:tmpOutPath errorOut:errorOut]) return nil;

    /* 6. verify */
    CFAbsoluteTime tVerify = CFAbsoluteTimeGetCurrent();
    [self progress:plan.addEnd status:T(@"校验产物…")];
    uint64_t patchOff = oreuiPatchOffset;
    zip_close(&zr);

    zip_reader v;
    memset(&v, 0, sizeof(v));
    if (zip_open(&v, tmpOutPath.fileSystemRepresentation, err, sizeof(err)) == 0) {
        long vi = zip_find(&v, binEntryName.UTF8String);
        if (vi < 0) vi = zip_find_suffix(&v, OPF(@"/%@", exeName).UTF8String);
        uint8_t got[8] = {0};
        BOOL verifyOK = (vi >= 0);
        if (verifyOK && removeOreUI) {
            verifyOK = (zip_peek(&v, (size_t)vi, patchOff, got, 8, err, sizeof(err)) == 0 &&
                        memcmp(got, kPatchBytes, 8) == 0);
        }
        if (!verifyOK) {
            zip_close(&v);
            [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
            return [self fail:(removeOreUI
                ? T(@"产物校验失败（补丁字节不一致），已删除输出")
                : T(@"产物校验失败（找不到主程序），已删除输出")) error:errorOut];
        }
        zip_close(&v);
    } else {
        [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
        return [self fail:OPF(@"产物无法重新打开校验：%s", err) error:errorOut];
    }

    if ([self abortIfCancelledWithReader:NULL writer:NULL writerOpen:NO
                              tempOutput:tmpOutPath errorOut:errorOut]) return nil;
    if (renamex_np(tmpOutPath.fileSystemRepresentation, outPath.fileSystemRepresentation, RENAME_EXCL) != 0) {
        int saved = errno;
        [[NSFileManager defaultManager] removeItemAtPath:tmpOutPath error:NULL];
        return [self fail:OPF(@"无法保存输出文件：%@", [NSString stringWithUTF8String:strerror(saved)]) error:errorOut];
    }

    [self cleanupWorkFiles];

    NSDictionary *outAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:outPath error:NULL];
    unsigned long long outSize = [outAttrs[NSFileSize] unsignedLongLongValue];
    OPDebugEng(@"校验通过（%@），用时 %.2f s",
               removeOreUI ? T(@"补丁 8 字节一致") : T(@"主程序存在"),
               CFAbsoluteTimeGetCurrent() - tVerify);
    OPDebugEng(@"==== 完成 %@ · %.1f MB → %.1f MB · 总耗时 %.1f s · 磁盘剩余 %.1f GB",
               outPath.lastPathComponent, srcSize / 1048576.0, outSize / 1048576.0,
               CFAbsoluteTimeGetCurrent() - tAll, OPFreeDiskBytes() / 1073741824.0);

    [self logLine:OPF(@"产物：%@", outPath.lastPathComponent)];
    if (self.pendingShaderExport) {
        [self progress:0.99f status:T(@"正在导出光影包…")];
    } else {
        [self progress:1.0f status:T(@"完成")];
    }
    return outPath;
}

/* 只检测：解出主程序并定位 getTechStackForScreen，不写补丁、不生成产物。 */
- (NSDictionary *)inspectIPA:(NSString *)srcPath error:(NSString **)errorOut
{
    char err[512] = {0};
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    self.cancelled = NO;
    self.workBinary = nil;
    self.workPlist = nil;

    [self progress:0.05f status:T(@"打开 IPA…")];
    if (zip_open(&zr, srcPath.fileSystemRepresentation, err, sizeof(err)) != 0) {
        [self fail:OPF(@"不是有效的 IPA/ZIP：%s", err) error:errorOut];
        return nil;
    }

    long plistIdx = -1;
    for (size_t i = 0; i < zr.n; i++) {
        const char *n = zr.ents[i].name;
        size_t l = strlen(n);
        if (l > 15 && strncmp(n, "Payload/", 8) == 0 && strcmp(n + l - 15, ".app/Info.plist") == 0) {
            plistIdx = (long)i;
            break;
        }
    }
    if (plistIdx < 0) {
        zip_close(&zr);
        [self fail:T(@"这个包里找不到 Payload/*.app/Info.plist") error:errorOut];
        return nil;
    }

    NSString *appDir = [NSString stringWithUTF8String:zr.ents[plistIdx].name];
    appDir = [appDir stringByDeletingLastPathComponent];

    self.workPlist = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_inspect.plist"];
    [[NSFileManager defaultManager] removeItemAtPath:self.workPlist error:NULL];
    if (zip_extract(&zr, (size_t)plistIdx, self.workPlist.fileSystemRepresentation, err, sizeof(err)) != 0) {
        zip_close(&zr);
        [self fail:OPF(@"读取 Info.plist 失败：%s", err) error:errorOut];
        return nil;
    }

    NSDictionary *info = nil;
    NSData *plistData = [NSData dataWithContentsOfFile:self.workPlist];
    if (plistData) {
        info = [NSPropertyListSerialization propertyListWithData:plistData
                                                         options:0
                                                          format:NULL
                                                           error:NULL];
    }
    if (![info isKindOfClass:[NSDictionary class]]) {
        zip_close(&zr);
        [self fail:T(@"读取 Info.plist 失败") error:errorOut];
        return nil;
    }
    NSString *exeName = info[@"CFBundleExecutable"];
    NSString *version = info[@"CFBundleShortVersionString"];
    NSString *build   = info[@"CFBundleVersion"];
    NSString *bundleId = info[@"CFBundleIdentifier"];
    if (![exeName isKindOfClass:[NSString class]] || exeName.length == 0) exeName = @"minecraftpe";

    NSString *binEntryName = [appDir stringByAppendingPathComponent:exeName];
    long binIdx = zip_find(&zr, binEntryName.UTF8String);
    if (binIdx < 0) {
        binIdx = zip_find_suffix(&zr, [OPF(@"/%@", exeName) UTF8String]);
    }
    if (binIdx < 0) {
        zip_close(&zr);
        [self fail:OPF(@"找不到可执行文件 %@", exeName) error:errorOut];
        return nil;
    }

    unsigned long long binUsize = zr.ents[binIdx].usize;
    NSDictionary *srcAttrs = [[NSFileManager defaultManager] attributesOfItemAtPath:srcPath error:NULL];
    unsigned long long srcSize = [srcAttrs[NSFileSize] unsignedLongLongValue];
    unsigned long long needBytes = srcSize + binUsize + 64ULL * 1024ULL * 1024ULL;
    unsigned long long freeBytes = OPFreeDiskBytes();
    if (freeBytes < needBytes) {
        zip_close(&zr);
        [self fail:OPF(@"磁盘空间不足：至少需要 %.1f GB，当前可用 %.1f GB",
                       needBytes / 1073741824.0, freeBytes / 1073741824.0)
           error:errorOut];
        return nil;
    }

    if ([self abortIfCancelledWithReader:&zr writer:NULL writerOpen:NO tempOutput:nil errorOut:errorOut]) {
        return nil;
    }

    [self progress:0.20f status:T(@"解开主程序…")];
    self.workBinary = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_inspect.bin"];
    [[NSFileManager defaultManager] removeItemAtPath:self.workBinary error:NULL];
    if (zip_extract(&zr, (size_t)binIdx, self.workBinary.fileSystemRepresentation, err, sizeof(err)) != 0) {
        zip_close(&zr);
        [self fail:OPF(@"解开主程序失败：%s", err) error:errorOut];
        return nil;
    }
    if ([self abortIfCancelledWithReader:&zr writer:NULL writerOpen:NO tempOutput:nil errorOut:errorOut]) {
        return nil;
    }

    [self progress:0.60f status:T(@"分析 Mach-O…")];
    mo_t mo;
    int mfd = -1;
    mo_cand cand;
    memset(&cand, 0, sizeof(cand));
    if (mo_open(&mo, self.workBinary.fileSystemRepresentation, &mfd, err, sizeof(err)) != 0) {
        zip_close(&zr);
        [self fail:OPF(@"Mach-O 解析失败：%s", err) error:errorOut];
        return nil;
    }

    int locateRC = mo_locate(&mo, &cand, err, sizeof(err));
    mo_close(&mo, mfd);
    zip_close(&zr);
    if (locateRC != 0) {
        [self fail:OPF(@"找不到 getTechStackForScreen：%s", err) error:errorOut];
        return nil;
    }

    [self progress:0.95f status:T(@"检测完成")];
    NSDictionary *result = @{
        @"patched": @(cand.patched != 0),
        @"method": [NSString stringWithUTF8String:cand.method],
        @"offset": @(cand.off),
        @"score": @(cand.score),
        @"why": [NSString stringWithUTF8String:cand.why],
        @"exe": exeName ?: @"?",
        @"version": version ?: @"?",
        @"build": build ?: @"?",
        @"bundleId": bundleId ?: @"?",
        @"binSize": @(binUsize),
    };
    [[NSFileManager defaultManager] removeItemAtPath:self.workBinary error:NULL];
    [[NSFileManager defaultManager] removeItemAtPath:self.workPlist error:NULL];
    self.workBinary = nil;
    self.workPlist = nil;
    return result;
}

@end

/* iOS 12 的 UIButton 不会按多行标题自动撑高；这里按实际宽度算高度 */
@interface OPMultilineButton : UIButton
@property (nonatomic, assign) BOOL capsuleStyle;
@end

@implementation OPMultilineButton

- (CGSize)intrinsicContentSize
{
    CGSize size = [super intrinsicContentSize];
    if (self.titleLabel.numberOfLines == 1 || self.titleLabel.text.length == 0) return size;
    CGFloat available = self.titleLabel.preferredMaxLayoutWidth;
    if (available <= 0) {
        available = CGRectGetWidth(self.bounds)
            - self.contentEdgeInsets.left - self.contentEdgeInsets.right;
    }
    if (available <= 0) return size;
    CGSize fit = [self.titleLabel sizeThatFits:CGSizeMake(available, CGFLOAT_MAX)];
    size.height = MAX(size.height, ceil(fit.height)
                      + self.contentEdgeInsets.top + self.contentEdgeInsets.bottom);
    size.width = MAX(size.width, ceil(fit.width)
                     + self.contentEdgeInsets.left + self.contentEdgeInsets.right);
    return size;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    if (self.capsuleStyle) {
        self.layer.cornerRadius = CGRectGetHeight(self.bounds) / 2.0;
    }
    if (self.titleLabel.numberOfLines == 1) return;
    CGFloat available = CGRectGetWidth(self.bounds)
        - self.contentEdgeInsets.left - self.contentEdgeInsets.right;
    if (available <= 0) return;
    if (fabs(self.titleLabel.preferredMaxLayoutWidth - available) > 0.5) {
        self.titleLabel.preferredMaxLayoutWidth = available;
        [self invalidateIntrinsicContentSize];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
    [super traitCollectionDidChange:previous];
    if (previous &&
        ![previous.preferredContentSizeCategory
          isEqualToString:self.traitCollection.preferredContentSizeCategory]) {
        [self invalidateIntrinsicContentSize];
    }
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    self.titleLabel.alpha = highlighted ? 0.6 : 1.0;
    if (!self.capsuleStyle || OPReduceMotionEnabled()) return;
    if (OPModernUIEnabled()) {
        if (highlighted) {
            [UIView animateWithDuration:0.12
                                  delay:0
                                options:(UIViewAnimationOptionCurveEaseOut |
                                         UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionAllowUserInteraction)
                             animations:^{
                self.transform = CGAffineTransformMakeScale(0.97, 0.97);
            } completion:nil];
        } else {
            [UIView animateWithDuration:0.26
                                  delay:0
                 usingSpringWithDamping:0.62
                  initialSpringVelocity:0.5
                                options:(UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionAllowUserInteraction)
                             animations:^{
                self.transform = CGAffineTransformIdentity;
            } completion:nil];
        }
    }
}

@end

static void OPApplyModernButtonStyle(UIButton *b, BOOL primary, CGFloat height)
{
    if (OPModernUIEnabled()) {
        if ([b isKindOfClass:[OPMultilineButton class]]) {
            ((OPMultilineButton *)b).capsuleStyle = YES;
        }
        b.layer.cornerRadius = height / 2.0;
        b.clipsToBounds = YES;
        if (!primary) {
            b.backgroundColor = [OPAccentColor() colorWithAlphaComponent:0.12];
            b.layer.borderWidth = 0.0;
        }
        [b.heightAnchor constraintGreaterThanOrEqualToConstant:height].active = YES;
    }
    if (OPButtonShapesEnabled()) {
        b.layer.borderWidth = MAX(b.layer.borderWidth, 1.0);
        UIColor *border = primary ? [UIColor colorWithWhite:1.0 alpha:0.85] : OPAccentColor();
        b.layer.borderColor = border.CGColor;
    }
}

/* 面板标题旁的浅色圆角图标底；iOS 12 没有 SF Symbols，返回 nil 由调用方退回到纯文字。 */
static UIView *OPIconBadge(NSString *symbolName, UIColor *tint, CGFloat side, CGFloat radius)
{
    if (symbolName.length == 0) return nil;
    UIImage *image = OPIconImage(symbolName, side * 0.44, tint);
    if (!image) return nil;

    UIView *box = [[UIView alloc] init];
    box.translatesAutoresizingMaskIntoConstraints = NO;
    box.backgroundColor = [tint colorWithAlphaComponent:0.13];
    box.layer.cornerRadius = radius;
    if (@available(iOS 13.0, *)) box.layer.cornerCurve = @"continuous";

    UIImageView *icon = [[UIImageView alloc] initWithImage:image];
    icon.translatesAutoresizingMaskIntoConstraints = NO;
    icon.tintColor = tint;
    icon.contentMode = UIViewContentModeScaleAspectFit;
    icon.isAccessibilityElement = NO;
    [box addSubview:icon];
    [NSLayoutConstraint activateConstraints:@[
        [box.widthAnchor constraintEqualToConstant:side],
        [box.heightAnchor constraintEqualToConstant:side],
        [icon.centerXAnchor constraintEqualToAnchor:box.centerXAnchor],
        [icon.centerYAnchor constraintEqualToAnchor:box.centerYAnchor],
    ]];
    return box;
}

/* ------------------------------------------------------------------ */
/* File row                                                            */
/* ------------------------------------------------------------------ */

typedef NS_ENUM(NSInteger, OPFileRowSelectionStyle) {
    OPFileRowSelectionStyleLegacySingle = 0,
    OPFileRowSelectionStyleLegacyMulti,
    OPFileRowSelectionStyleRadio,
    OPFileRowSelectionStyleCheckbox,
};

/* 新 UI 多选复选框：自绘圆角方框 + 勾，使用短促的描边动画，避免 Unicode 字形/弹簧缩放看起来不一致。 */
@interface OPCheckboxView : UIView
@property (nonatomic, assign, getter=isChecked) BOOL checked;
- (void)setChecked:(BOOL)checked animated:(BOOL)animated;
@end

@implementation OPCheckboxView
{
    CAShapeLayer *_boxLayer;
    CAShapeLayer *_checkLayer;
    BOOL _checked;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.backgroundColor = [UIColor clearColor];

    _boxLayer = [CAShapeLayer layer];
    _boxLayer.fillColor = [UIColor clearColor].CGColor;
    _boxLayer.lineWidth = 1.5;
    [self.layer addSublayer:_boxLayer];

    _checkLayer = [CAShapeLayer layer];
    _checkLayer.fillColor = [UIColor clearColor].CGColor;
    _checkLayer.strokeColor = [UIColor whiteColor].CGColor;
    _checkLayer.lineWidth = 2.2;
    _checkLayer.lineCap = kCALineCapRound;
    _checkLayer.lineJoin = kCALineJoinRound;
    _checkLayer.strokeEnd = 0.0;
    [self.layer addSublayer:_checkLayer];
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGFloat scale = self.contentScaleFactor;
    _boxLayer.contentsScale = scale;
    _checkLayer.contentsScale = scale;
    _boxLayer.frame = self.bounds;
    _checkLayer.frame = self.bounds;

    BOOL high = OPIncreaseContrastEnabled();
    _boxLayer.lineWidth = high ? 2.0 : 1.5;
    _checkLayer.lineWidth = high ? 2.6 : 2.2;
    CGFloat inset = high ? 1.0 : 1.5;
    UIBezierPath *box = [UIBezierPath bezierPathWithRoundedRect:CGRectInset(self.bounds, inset, inset)
                                                       cornerRadius:5.0];
    _boxLayer.path = box.CGPath;

    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    UIBezierPath *check = [UIBezierPath bezierPath];
    [check moveToPoint:CGPointMake(w * 0.26, h * 0.52)];
    [check addLineToPoint:CGPointMake(w * 0.42, h * 0.68)];
    [check addLineToPoint:CGPointMake(w * 0.73, h * 0.32)];
    _checkLayer.path = check.CGPath;
    if (![_checkLayer animationForKey:@"strokeEnd"]) {
        [self applyStateAnimated:NO];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
    [super traitCollectionDidChange:previous];
    [self applyStateAnimated:NO];
}

- (void)setChecked:(BOOL)checked
{
    [self setChecked:checked animated:NO];
}

- (void)setChecked:(BOOL)checked animated:(BOOL)animated
{
    _checked = checked;
    [self applyStateAnimated:animated];
}

- (void)applyStateAnimated:(BOOL)animated
{
    UIColor *accent = OPAccentColor();
    UIColor *secondary = OPSecondaryLabelColor();
    UIColor *border = _checked ? accent : secondary;
    UIColor *fill = _checked ? accent : [UIColor clearColor];
    if (@available(iOS 13.0, *)) {
        border = [border resolvedColorWithTraitCollection:self.traitCollection];
        fill = [fill resolvedColorWithTraitCollection:self.traitCollection];
    }
    CGColorRef newFill = fill.CGColor;
    CGColorRef newBorder = border.CGColor;
    CGColorRef newCheck = [UIColor whiteColor].CGColor;
    CGFloat target = _checked ? 1.0 : 0.0;

    if (!animated || OPReduceMotionEnabled()) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _boxLayer.fillColor = newFill;
        _boxLayer.strokeColor = newBorder;
        _checkLayer.strokeColor = newCheck;
        _checkLayer.strokeEnd = target;
        [CATransaction commit];
        return;
    }

    CGColorRef oldFill = _boxLayer.fillColor;
    CGColorRef oldBorder = _boxLayer.strokeColor;
    CGFloat oldEnd = _checkLayer.strokeEnd;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _boxLayer.fillColor = newFill;
    _boxLayer.strokeColor = newBorder;
    _checkLayer.strokeColor = newCheck;
    _checkLayer.strokeEnd = target;

    CABasicAnimation *fillAnim = [CABasicAnimation animationWithKeyPath:@"fillColor"];
    fillAnim.fromValue = (__bridge id)oldFill;
    fillAnim.toValue = (__bridge id)newFill;
    fillAnim.duration = 0.16;
    [_boxLayer addAnimation:fillAnim forKey:@"fillColor"];

    CABasicAnimation *borderAnim = [CABasicAnimation animationWithKeyPath:@"strokeColor"];
    borderAnim.fromValue = (__bridge id)oldBorder;
    borderAnim.toValue = (__bridge id)newBorder;
    borderAnim.duration = 0.16;
    [_boxLayer addAnimation:borderAnim forKey:@"strokeColor"];

    CABasicAnimation *checkAnim = [CABasicAnimation animationWithKeyPath:@"strokeEnd"];
    checkAnim.fromValue = @(oldEnd);
    checkAnim.toValue = @(target);
    checkAnim.duration = 0.22;
    checkAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_checkLayer addAnimation:checkAnim forKey:@"strokeEnd"];
    [CATransaction commit];
}
@end

/* 新 UI 单选圆环：与多选复选框同 20pt 外框，使用圆环 + 圆点并避免字形大小不一致。 */
@interface OPRadioView : UIView
@property (nonatomic, assign, getter=isChecked) BOOL checked;
- (void)setChecked:(BOOL)checked animated:(BOOL)animated;
@end

@implementation OPRadioView
{
    CAShapeLayer *_ringLayer;
    CAShapeLayer *_dotLayer;
    BOOL _checked;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.userInteractionEnabled = NO;
    self.isAccessibilityElement = NO;
    self.backgroundColor = [UIColor clearColor];

    _ringLayer = [CAShapeLayer layer];
    _ringLayer.fillColor = [UIColor clearColor].CGColor;
    _ringLayer.lineWidth = 1.5;
    [self.layer addSublayer:_ringLayer];

    _dotLayer = [CAShapeLayer layer];
    _dotLayer.fillColor = OPAccentColor().CGColor;
    _dotLayer.opacity = 0.0;
    [self.layer addSublayer:_dotLayer];
    return self;
}

- (void)layoutSubviews
{
    [super layoutSubviews];
    CGFloat scale = self.contentScaleFactor;
    _ringLayer.contentsScale = scale;
    _dotLayer.contentsScale = scale;
    _ringLayer.frame = self.bounds;
    _dotLayer.frame = self.bounds;

    BOOL high = OPIncreaseContrastEnabled();
    _ringLayer.lineWidth = high ? 2.0 : 1.5;
    CGFloat inset = high ? 1.0 : 1.5;
    CGFloat w = CGRectGetWidth(self.bounds);
    CGFloat h = CGRectGetHeight(self.bounds);
    CGFloat diameter = MIN(w, h) - inset * 2.0;
    CGRect ringRect = CGRectMake((w - diameter) / 2.0, (h - diameter) / 2.0,
                                 diameter, diameter);
    _ringLayer.path = [UIBezierPath bezierPathWithOvalInRect:ringRect].CGPath;

    CGFloat dotRadius = MIN(w, h) * 0.22;
    CGRect dotRect = CGRectMake(w / 2.0 - dotRadius, h / 2.0 - dotRadius,
                                dotRadius * 2.0, dotRadius * 2.0);
    _dotLayer.path = [UIBezierPath bezierPathWithOvalInRect:dotRect].CGPath;
    if (![_dotLayer animationForKey:@"opacity"] &&
        ![_ringLayer animationForKey:@"strokeColor"]) {
        [self applyStateAnimated:NO];
    }
}

- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
    [super traitCollectionDidChange:previous];
    [self applyStateAnimated:NO];
}

- (void)setChecked:(BOOL)checked
{
    [self setChecked:checked animated:NO];
}

- (void)setChecked:(BOOL)checked animated:(BOOL)animated
{
    _checked = checked;
    [self applyStateAnimated:animated];
}

- (void)applyStateAnimated:(BOOL)animated
{
    UIColor *accent = OPAccentColor();
    UIColor *secondary = OPSecondaryLabelColor();
    UIColor *ring = _checked ? accent : secondary;
    UIColor *dot = accent;
    if (@available(iOS 13.0, *)) {
        ring = [ring resolvedColorWithTraitCollection:self.traitCollection];
        dot = [dot resolvedColorWithTraitCollection:self.traitCollection];
    }
    CGColorRef newRing = ring.CGColor;
    CGColorRef newDot = dot.CGColor;
    CGFloat target = _checked ? 1.0 : 0.0;

    if (!animated || OPReduceMotionEnabled()) {
        [CATransaction begin];
        [CATransaction setDisableActions:YES];
        _ringLayer.strokeColor = newRing;
        _dotLayer.fillColor = newDot;
        _dotLayer.opacity = (float)target;
        [CATransaction commit];
        return;
    }

    CGColorRef oldRing = _ringLayer.strokeColor;
    float oldOpacity = _dotLayer.opacity;
    [CATransaction begin];
    [CATransaction setDisableActions:YES];
    _ringLayer.strokeColor = newRing;
    _dotLayer.fillColor = newDot;
    _dotLayer.opacity = (float)target;

    CABasicAnimation *ringAnim = [CABasicAnimation animationWithKeyPath:@"strokeColor"];
    ringAnim.fromValue = (__bridge id)oldRing;
    ringAnim.toValue = (__bridge id)newRing;
    ringAnim.duration = 0.16;
    [_ringLayer addAnimation:ringAnim forKey:@"strokeColor"];

    CABasicAnimation *dotAnim = [CABasicAnimation animationWithKeyPath:@"opacity"];
    dotAnim.fromValue = @(oldOpacity);
    dotAnim.toValue = @(target);
    dotAnim.duration = 0.18;
    dotAnim.timingFunction = [CAMediaTimingFunction functionWithName:kCAMediaTimingFunctionEaseOut];
    [_dotLayer addAnimation:dotAnim forKey:@"opacity"];
    [CATransaction commit];
}
@end

@interface OPFileRow : UIControl <UIGestureRecognizerDelegate, UIContextMenuInteractionDelegate>
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UILabel *checkLabel;
@property (nonatomic, copy) void (^onDelete)(OPFileRow *row);
@property (nonatomic, copy) void (^onShare)(OPFileRow *row);
@property (nonatomic, copy) void (^onLongPress)(OPFileRow *row);
@property (nonatomic, copy) void (^onWillOpen)(OPFileRow *row);
@property (nonatomic, assign) BOOL swipeOpen;
@property (nonatomic, assign) BOOL swipeEnabled;
@property (nonatomic, assign) BOOL selectionCircleStyle;
@property (nonatomic, assign) OPFileRowSelectionStyle selectionStyle;
- (void)setSelectedState:(BOOL)selected;
- (void)setSelectedState:(BOOL)selected animated:(BOOL)animated;
- (void)setSelectionCircleStyle:(BOOL)circle;
- (void)closeSwipeAnimated:(BOOL)animated;
- (void)openSwipeForPreview;
- (void)settleTo:(CGFloat)target animated:(BOOL)animated;
@end

static const CGFloat kOPDeleteWidth = 56.0;
static const CGFloat kOPShareWidth  = 56.0;
static const CGFloat kOPSwipeTotal  = kOPDeleteWidth + kOPShareWidth;

@implementation OPFileRow
{
    UIView   *_content;
    UIButton *_deleteButton;
    UIButton *_shareButton;
    OPCheckboxView *_checkboxView;
    OPRadioView *_radioView;
    CGFloat   _offset;
    CGFloat   _panStart;
}

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;
    self.clipsToBounds = YES;
    self.backgroundColor = [UIColor clearColor];

    _deleteButton = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    _deleteButton.translatesAutoresizingMaskIntoConstraints = NO;
    _deleteButton.backgroundColor = OPRedColor();
    [_deleteButton setTitle:T(@"删除") forState:UIControlStateNormal];
    [_deleteButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _deleteButton.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightSemibold);
    OPConfigureButtonTitle(_deleteButton);
    _deleteButton.clipsToBounds = YES;
    _deleteButton.hidden = YES;   /* 关闭状态下不参与命中测试 */
    [_deleteButton addTarget:self action:@selector(deleteTapped)
            forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_deleteButton];

    _shareButton = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    _shareButton.translatesAutoresizingMaskIntoConstraints = NO;
    _shareButton.backgroundColor = OPAccentColor();
    [_shareButton setTitle:T(@"分享") forState:UIControlStateNormal];
    [_shareButton setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    _shareButton.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightSemibold);
    OPConfigureButtonTitle(_shareButton);
    _shareButton.clipsToBounds = YES;
    _shareButton.hidden = YES;
    [_shareButton addTarget:self action:@selector(shareTapped)
           forControlEvents:UIControlEventTouchUpInside];
    [self addSubview:_shareButton];

    _content = [[UIView alloc] init];
    _content.translatesAutoresizingMaskIntoConstraints = NO;
    _content.backgroundColor = OPCardBG();
    _content.userInteractionEnabled = NO;   /* 触摸要落回 UIControl，否则点行没反应 */
    [self addSubview:_content];

    _titleLabel = OPLabel(@"", OPFont(UIFontTextStyleBody, UIFontWeightSemibold), OPLabelColor());
    _subLabel = OPLabel(@"", OPFont(UIFontTextStyleFootnote, UIFontWeightRegular), OPSecondaryLabelColor());
    _checkLabel = OPLabel(@"", OPFont(UIFontTextStyleBody, UIFontWeightBold), OPAccentColor());
    _checkLabel.textAlignment = NSTextAlignmentRight;
    [_checkLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    UIStackView *text = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _subLabel]];
    text.axis = UILayoutConstraintAxisVertical;
    text.spacing = 2.0;
    text.translatesAutoresizingMaskIntoConstraints = NO;

    UIStackView *leading = [[UIStackView alloc] init];
    leading.axis = UILayoutConstraintAxisHorizontal;
    leading.alignment = UIStackViewAlignmentCenter;
    leading.spacing = 0.0;
    leading.translatesAutoresizingMaskIntoConstraints = NO;
    if (OPModernUIEnabled()) {
        UIView *iconBox = [[UIView alloc] init];
        iconBox.translatesAutoresizingMaskIntoConstraints = NO;
        iconBox.backgroundColor = [OPAccentColor() colorWithAlphaComponent:0.12];
        iconBox.layer.cornerRadius = 8.0;
        if (@available(iOS 13.0, *)) iconBox.layer.cornerCurve = @"continuous";
        UIImageView *icon = [[UIImageView alloc] initWithImage:
            OPIconImage(@"doc.fill", 17.0, OPAccentColor())];
        icon.tintColor = OPAccentColor();
        icon.translatesAutoresizingMaskIntoConstraints = NO;
        icon.isAccessibilityElement = NO;
        [iconBox addSubview:icon];
        [NSLayoutConstraint activateConstraints:@[
            [iconBox.widthAnchor constraintEqualToConstant:32.0],
            [iconBox.heightAnchor constraintEqualToConstant:32.0],
            [icon.centerXAnchor constraintEqualToAnchor:iconBox.centerXAnchor],
            [icon.centerYAnchor constraintEqualToAnchor:iconBox.centerYAnchor],
        ]];
        [leading addArrangedSubview:iconBox];
        leading.spacing = 16.0;
    }
    [leading addArrangedSubview:text];

    [_content addSubview:leading];
    [_content addSubview:_checkLabel];
    _checkLabel.translatesAutoresizingMaskIntoConstraints = NO;
    if (OPModernUIEnabled()) {
        _checkboxView = [[OPCheckboxView alloc] initWithFrame:CGRectZero];
        _checkboxView.translatesAutoresizingMaskIntoConstraints = NO;
        _checkboxView.hidden = YES;
        [_content addSubview:_checkboxView];
        _radioView = [[OPRadioView alloc] initWithFrame:CGRectZero];
        _radioView.translatesAutoresizingMaskIntoConstraints = NO;
        _radioView.hidden = YES;
        [_content addSubview:_radioView];
    }

    [NSLayoutConstraint activateConstraints:@[
        [_content.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_content.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_content.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_content.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],

        [_deleteButton.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_deleteButton.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_deleteButton.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_deleteButton.widthAnchor constraintEqualToConstant:kOPDeleteWidth],

        [_shareButton.trailingAnchor constraintEqualToAnchor:_deleteButton.leadingAnchor],
        [_shareButton.topAnchor constraintEqualToAnchor:self.topAnchor],
        [_shareButton.bottomAnchor constraintEqualToAnchor:self.bottomAnchor],
        [_shareButton.widthAnchor constraintEqualToConstant:kOPShareWidth],

        [leading.leadingAnchor constraintEqualToAnchor:_content.leadingAnchor],
        [leading.topAnchor constraintEqualToAnchor:_content.topAnchor constant:12],
        [leading.bottomAnchor constraintEqualToAnchor:_content.bottomAnchor constant:-12],
        [leading.trailingAnchor constraintLessThanOrEqualToAnchor:_checkLabel.leadingAnchor constant:-8],
        [_checkLabel.trailingAnchor constraintEqualToAnchor:_content.trailingAnchor],
        [_checkLabel.centerYAnchor constraintEqualToAnchor:_content.centerYAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:56],
    ]];
    if (_checkboxView) {
        [NSLayoutConstraint activateConstraints:@[
            [_checkboxView.trailingAnchor constraintEqualToAnchor:_content.trailingAnchor],
            [_checkboxView.centerYAnchor constraintEqualToAnchor:_content.centerYAnchor],
            [_checkboxView.widthAnchor constraintEqualToConstant:20.0],
            [_checkboxView.heightAnchor constraintEqualToConstant:20.0],
            [_radioView.trailingAnchor constraintEqualToAnchor:_content.trailingAnchor],
            [_radioView.centerYAnchor constraintEqualToAnchor:_content.centerYAnchor],
            [_radioView.widthAnchor constraintEqualToConstant:20.0],
            [_radioView.heightAnchor constraintEqualToConstant:20.0],
        ]];
    }

    UIPanGestureRecognizer *pan = [[UIPanGestureRecognizer alloc] initWithTarget:self
                                                                        action:@selector(handlePan:)];
    pan.delegate = self;
    [self addGestureRecognizer:pan];

    if (@available(iOS 13.0, *)) {
        UIContextMenuInteraction *menu =
            [[UIContextMenuInteraction alloc] initWithDelegate:self];
        [self addInteraction:menu];      /* 重按（3D Touch）与长按都会触发 */
    } else {
        UILongPressGestureRecognizer *press =
            [[UILongPressGestureRecognizer alloc] initWithTarget:self action:@selector(handleLongPress:)];
        press.minimumPressDuration = 0.45;
        press.allowableMovement = 12.0;
        press.delegate = self;
        [self addGestureRecognizer:press];
    }

    self.swipeEnabled = YES;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityHint = T(@"轻点选择；长按可分享或删除");
    UIAccessibilityCustomAction *remove =
        [[UIAccessibilityCustomAction alloc] initWithName:T(@"删除")
                                                  target:self
                                                selector:@selector(accessibilityDelete)];
    UIAccessibilityCustomAction *share =
        [[UIAccessibilityCustomAction alloc] initWithName:T(@"分享")
                                                  target:self
                                                selector:@selector(accessibilityShare)];
    self.accessibilityCustomActions = @[share, remove];
    return self;
}

- (BOOL)gestureRecognizerShouldBegin:(UIGestureRecognizer *)gestureRecognizer
{
    if ([gestureRecognizer isKindOfClass:[UIPanGestureRecognizer class]]) {
        if (!self.swipeEnabled) return NO;
        CGPoint v = [(UIPanGestureRecognizer *)gestureRecognizer velocityInView:self];
        return fabs(v.x) > fabs(v.y);
    }
    return YES;
}

- (void)handlePan:(UIPanGestureRecognizer *)gesture
{
    switch (gesture.state) {
        case UIGestureRecognizerStateBegan:
            _panStart = _offset;
            _deleteButton.hidden = NO;      /* 跟着手指一起出来，不要等松手才出现 */
            self.checkLabel.hidden = YES;
            [self cancelTrackingWithEvent:nil];
            if (self.onWillOpen) self.onWillOpen(self);
            break;
        case UIGestureRecognizerStateChanged: {
            CGFloat dx = [gesture translationInView:self].x;
            CGFloat off = _panStart - dx;
            off = MAX(0.0, MIN(kOPSwipeTotal, off));
            _offset = off;
            _shareButton.hidden = (off <= kOPDeleteWidth + 0.5);
            _content.transform = CGAffineTransformMakeTranslation(-off, 0);
            break;
        }
        default: {
            CGFloat vx = [gesture velocityInView:self].x;
            CGFloat target = 0.0;
            if (vx < -300.0) target = kOPSwipeTotal;
            else if (_offset >= kOPSwipeTotal * 0.75) target = kOPSwipeTotal;
            else if (_offset >= kOPDeleteWidth * 0.45) target = kOPDeleteWidth;
            [self settleTo:target animated:YES];
            break;
        }
    }
}

- (UIContextMenuConfiguration *)contextMenuInteraction:(UIContextMenuInteraction *)interaction
                       configurationForMenuAtLocation:(CGPoint)location
{
    if (!self.userInteractionEnabled) return nil;

    __weak typeof(self) weakSelf = self;
    UIAction *share = [UIAction actionWithTitle:T(@"分享")
                                          image:[UIImage systemImageNamed:@"square.and.arrow.up"]
                                     identifier:nil
                                        handler:^(UIAction *a) {
        if (weakSelf.onShare) weakSelf.onShare(weakSelf);
    }];
    UIAction *del = [UIAction actionWithTitle:T(@"删除")
                                        image:[UIImage systemImageNamed:@"trash"]
                                   identifier:nil
                                      handler:^(UIAction *a) {
        if (weakSelf.onDelete) weakSelf.onDelete(weakSelf);
    }];
    del.attributes = UIMenuElementAttributesDestructive;

    NSString *title = self.titleLabel.text ?: @"";
    UIMenu *menu = [UIMenu menuWithTitle:title children:@[share, del]];
    return [UIContextMenuConfiguration configurationWithIdentifier:nil
                                                   previewProvider:nil
                                                    actionProvider:^UIMenu *(NSArray<UIMenuElement *> *suggested) {
        return menu;
    }];
}

- (void)handleLongPress:(UILongPressGestureRecognizer *)gesture
{
    if (gesture.state != UIGestureRecognizerStateBegan) return;
    if (!self.userInteractionEnabled) return;
    [self cancelTrackingWithEvent:nil];
    if (self.swipeOpen) [self closeSwipeAnimated:YES];
    UIImpactFeedbackGenerator *fb = [[UIImpactFeedbackGenerator alloc] initWithStyle:UIImpactFeedbackStyleMedium];
    [fb impactOccurred];
    if (self.onLongPress) self.onLongPress(self);
}

- (void)setOpen:(BOOL)open animated:(BOOL)animated
{
    [self settleTo:(open ? kOPSwipeTotal : 0.0) animated:animated];
}

- (void)settleTo:(CGFloat)target animated:(BOOL)animated
{
    if (animated && OPReduceMotionEnabled()) animated = NO;
    BOOL open = target > 0.0;
    self.swipeOpen = open;
    if (OPModernUIEnabled()) {
        /* 新 UI 的圆环/复选框是独立视图；关闭滑动后不能把旧的字形圆环重新露出来。 */
        self.checkLabel.hidden = YES;
    } else {
        self.checkLabel.hidden = open;
    }
    _offset = target;
    if (open) { _deleteButton.hidden = NO; }
    _shareButton.hidden = (target < kOPSwipeTotal - 0.5);
    void (^apply)(void) = ^{
        self->_content.transform = CGAffineTransformMakeTranslation(-self->_offset, 0);
    };
    void (^done)(BOOL) = ^(BOOL finished) {
        if (!open) { self->_deleteButton.hidden = YES; self->_shareButton.hidden = YES; }
    };
    if (animated) {
        [UIView animateWithDuration:0.24 delay:0
                            options:UIViewAnimationOptionCurveEaseOut
                         animations:apply completion:done];
    } else {
        apply();
        done(YES);
    }
}

- (void)openSwipeForPreview
{
    [self setOpen:YES animated:NO];
}

- (void)closeSwipeAnimated:(BOOL)animated
{
    if (!self.swipeOpen && _offset == 0.0) return;
    [self setOpen:NO animated:animated];
}

- (void)shareTapped
{
    [self setOpen:NO animated:NO];
    if (self.onShare) self.onShare(self);
}

- (void)deleteTapped
{
    [self setOpen:NO animated:NO];
    if (self.onDelete) self.onDelete(self);
}

- (BOOL)accessibilityDelete
{
    if (self.onDelete) self.onDelete(self);
    return YES;
}

- (BOOL)accessibilityShare
{
    if (self.onShare) self.onShare(self);
    return YES;
}

- (void)setSelectedState:(BOOL)selected
{
    [self setSelectedState:selected animated:NO];
}

- (void)setSelectedState:(BOOL)selected animated:(BOOL)animated
{
    if (self.selectionStyle == OPFileRowSelectionStyleCheckbox) {
        self.accessibilityValue = selected ? T(@"已勾选") : T(@"未勾选");
    } else {
        self.accessibilityValue = selected ? T(@"已选择") : T(@"未选择");
    }
    if (OPModernUIEnabled()) {
        self.accessibilityTraits = UIAccessibilityTraitButton |
            (selected ? UIAccessibilityTraitSelected : 0);
    }
    if (self.selectionStyle == OPFileRowSelectionStyleCheckbox) {
        /* 复选框用自绘图层，避免 Unicode 字形和弹簧缩放带来的不一致。 */
        self.checkLabel.text = selected ? @"\u2611\uFE0E" : @"\u2610\uFE0E";
        self.checkLabel.hidden = YES;
        _checkboxView.hidden = NO;
        _radioView.hidden = YES;
        [_checkboxView setChecked:selected animated:animated];
        return;
    }
    if (self.selectionStyle == OPFileRowSelectionStyleRadio) {
        /* 单选圆环与复选框同 20pt 外框，避免 Unicode 圆点显得更小。 */
        self.checkLabel.text = selected ? @"◉" : @"○";
        self.checkLabel.hidden = YES;
        _checkboxView.hidden = YES;
        _radioView.hidden = NO;
        [_radioView setChecked:selected animated:animated];
        return;
    }
    _checkboxView.hidden = YES;
    _radioView.hidden = YES;

    NSString *text = @"";
    BOOL hidden = NO;
    switch (self.selectionStyle) {
        case OPFileRowSelectionStyleLegacySingle:
            text = @"✓";
            hidden = !selected;
            break;
        case OPFileRowSelectionStyleLegacyMulti:
            text = selected ? @"✓" : @"○";
            break;
        case OPFileRowSelectionStyleRadio:
            text = selected ? @"◉" : @"○";
            break;
        case OPFileRowSelectionStyleCheckbox:
            break;   /* 已在上方提前返回 */
    }
    UIColor *color = selected ? OPAccentColor() : OPSecondaryLabelColor();
    if ([self.checkLabel.text isEqualToString:text] &&
        self.checkLabel.hidden == hidden &&
        [self.checkLabel.textColor isEqual:color]) {
        return;
    }

    if (!animated || OPReduceMotionEnabled()) {
        [self.checkLabel.layer removeAllAnimations];
        self.checkLabel.transform = CGAffineTransformIdentity;
        self.checkLabel.alpha = 1.0;
        self.checkLabel.text = text;
        self.checkLabel.textColor = color;
        self.checkLabel.hidden = hidden;
        return;
    }

    [self.checkLabel.layer removeAllAnimations];
    self.checkLabel.transform = CGAffineTransformIdentity;
    if (hidden) {
        self.checkLabel.alpha = 1.0;
        self.checkLabel.text = text;
        self.checkLabel.textColor = color;
        self.checkLabel.hidden = YES;
        return;
    }

    BOOL wasHidden = self.checkLabel.hidden;
    self.checkLabel.hidden = NO;
    if (wasHidden) {
        self.checkLabel.text = text;
        self.checkLabel.textColor = color;
        self.checkLabel.alpha = 0.0;
        self.checkLabel.transform = CGAffineTransformMakeScale(0.62, 0.62);
        [UIView animateWithDuration:0.26
                              delay:0
             usingSpringWithDamping:0.62
              initialSpringVelocity:0.5
                            options:(UIViewAnimationOptionAllowUserInteraction |
                                     UIViewAnimationOptionBeginFromCurrentState)
                         animations:^{
            self.checkLabel.alpha = 1.0;
            self.checkLabel.transform = CGAffineTransformIdentity;
        } completion:nil];
        return;
    }

    self.checkLabel.alpha = 1.0;
    [UIView transitionWithView:self.checkLabel
                      duration:0.16
                       options:(UIViewAnimationOptionTransitionCrossDissolve |
                                UIViewAnimationOptionAllowUserInteraction)
                    animations:^{
        self.checkLabel.text = text;
        self.checkLabel.textColor = color;
    } completion:nil];
    self.checkLabel.transform = CGAffineTransformMakeScale(0.78, 0.78);
    [UIView animateWithDuration:0.24
                          delay:0
         usingSpringWithDamping:0.65
          initialSpringVelocity:0.4
                        options:(UIViewAnimationOptionAllowUserInteraction |
                                 UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        self.checkLabel.transform = CGAffineTransformIdentity;
    } completion:nil];
}

- (void)setSelectionCircleStyle:(BOOL)circle
{
    _selectionCircleStyle = circle;   /* 直接写 ivar，避免 setter 递归 */
    if (OPModernUIEnabled()) {
        if (circle) {
            self.selectionStyle = OPFileRowSelectionStyleCheckbox;
            _checkboxView.hidden = NO;
            _radioView.hidden = YES;
            self.accessibilityHint = T(@"多选模式；轻点勾选或取消勾选；长按可分享或删除");
        } else {
            self.selectionStyle = OPFileRowSelectionStyleRadio;
            _checkboxView.hidden = YES;
            _radioView.hidden = NO;
            self.accessibilityHint = T(@"轻点选择或取消；长按可分享或删除");
        }
    } else {
        self.selectionStyle = circle ? OPFileRowSelectionStyleLegacyMulti
                                     : OPFileRowSelectionStyleLegacySingle;
        _checkboxView.hidden = YES;
        _radioView.hidden = YES;
    }
}
@end

/* ------------------------------------------------------------------ */
/* Main view controller                                                */
/* ------------------------------------------------------------------ */

/* 设置行：左标题、右值、最右 › */
@interface OPSettingRow : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *valueLabel;
@property (nonatomic, strong) UILabel *chevronLabel;
@end

@implementation OPSettingRow
- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = OPLabel(@"", OPFont(UIFontTextStyleBody, UIFontWeightRegular), OPLabelColor());
    _valueLabel = OPLabel(@"", OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());
    _valueLabel.textAlignment = NSTextAlignmentRight;
    _valueLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    _chevronLabel = OPLabel(@"›", OPFont(UIFontTextStyleBody, UIFontWeightRegular), OPSecondaryLabelColor());
    [_titleLabel setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    [_chevronLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [self addSubview:_titleLabel];
    [self addSubview:_valueLabel];
    [self addSubview:_chevronLabel];
    _valueLabel.translatesAutoresizingMaskIntoConstraints = NO;
    _chevronLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_titleLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_titleLabel.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:8],
        [_titleLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-8],
        [_valueLabel.leadingAnchor constraintGreaterThanOrEqualToAnchor:_titleLabel.trailingAnchor constant:12],
        [_valueLabel.trailingAnchor constraintEqualToAnchor:_chevronLabel.leadingAnchor constant:-8],
        [_valueLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [_valueLabel.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:8],
        [_valueLabel.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-8],
        [_chevronLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_chevronLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    return self;
}
- (NSString *)accessibilityLabel
{
    if (self.valueLabel.text.length) {
        return [NSString stringWithFormat:@"%@, %@", self.titleLabel.text ?: @"", self.valueLabel.text];
    }
    return self.titleLabel.text;
}
- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1.0;
}
@end

/* 虚线投放区：点一下选 IPA */
@interface OPDropZone : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *hintLabel;
@end

@implementation OPDropZone
{
    CAShapeLayer *_dashLayer;
}
- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = OPLabel(@"从「文件」选择 IPA", OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                          OPAccentColor());
    _titleLabel.textAlignment = NSTextAlignmentCenter;
    _hintLabel = OPLabel(@"也可以长按 IPA 分享到本应用", OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular),
                         OPSecondaryLabelColor());
    _hintLabel.textAlignment = NSTextAlignmentCenter;
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    self.accessibilityLabel = _titleLabel.text;
    self.accessibilityHint = _hintLabel.text;

    UIStackView *v = [[UIStackView alloc] initWithArrangedSubviews:@[_titleLabel, _hintLabel]];
    v.axis = UILayoutConstraintAxisVertical;
    v.spacing = 4.0;
    v.userInteractionEnabled = NO;
    v.translatesAutoresizingMaskIntoConstraints = NO;
    [self addSubview:v];
    [NSLayoutConstraint activateConstraints:@[
        [v.centerXAnchor constraintEqualToAnchor:self.centerXAnchor],
        [v.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [v.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.leadingAnchor constant:12],
        [v.trailingAnchor constraintLessThanOrEqualToAnchor:self.trailingAnchor constant:-12],
        [v.topAnchor constraintGreaterThanOrEqualToAnchor:self.topAnchor constant:12],
        [v.bottomAnchor constraintLessThanOrEqualToAnchor:self.bottomAnchor constant:-12],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:92],
    ]];

    _dashLayer = [CAShapeLayer layer];
    _dashLayer.strokeColor = [OPAccentColor() colorWithAlphaComponent:0.45].CGColor;
    _dashLayer.fillColor = [OPAccentColor() colorWithAlphaComponent:0.05].CGColor;
    _dashLayer.lineWidth = 1.2;
    _dashLayer.lineDashPattern = @[@5, @4];
    [self.layer addSublayer:_dashLayer];
    return self;
}
- (void)layoutSubviews
{
    [super layoutSubviews];
    _dashLayer.frame = self.bounds;
    UIBezierPath *p = [UIBezierPath bezierPathWithRoundedRect:self.bounds cornerRadius:12.0];
    _dashLayer.path = p.CGPath;
}
- (void)traitCollectionDidChange:(UITraitCollection *)previous
{
    [super traitCollectionDidChange:previous];
    _dashLayer.strokeColor = [OPAccentColor() colorWithAlphaComponent:0.45].CGColor;
    _dashLayer.fillColor = [OPAccentColor() colorWithAlphaComponent:0.05].CGColor;
}
@end

/* 鸣谢里的可点行                                                       */
/* ------------------------------------------------------------------ */

@interface OPLinkRow : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *chevronLabel;
@end


/* ------------------------------------------------------------------ */
/* 关于面板：分段、可滚动、左对齐                                       */
/* ------------------------------------------------------------------ */

@interface OPAboutSheet : UIViewController
@property (nonatomic, copy) NSString *versionText;
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *subLabel;
@property (nonatomic, strong) UIButton *doneButton;
@end

@implementation OPAboutSheet

- (UIView *)sectionTitle:(NSString *)text
{
    UILabel *l = OPLabel(text, OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                         OPSecondaryLabelColor());
    return l;
}

- (UIView *)bullet:(NSString *)text
{
    UILabel *l = OPLabel(text, OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor());
    return l;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    BOOL classic = !OPModernUIEnabled();
    self.view.backgroundColor = classic ? OPGroupedBG() : OPCardBG();

    UILabel *title = OPLabel(T(@"关于"), OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    self.titleLabel = title;
    UILabel *sub = OPLabel([NSString stringWithFormat:@"%@ %@", T(@"版本"), self.versionText ?: @"?"],
                           OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());
    self.subLabel = sub;

    UILabel *note = OPLabel(@"本界面版由原「Minecraft iOS IPA Ore UI 自动处理工具 1.0.1」重制而来，打补丁思路与三个 dylib 均来自原作者。感谢以上人员对本项目的贡献与支持。",
                            OPFont(UIFontTextStyleFootnote, UIFontWeightRegular), OPSecondaryLabelColor());

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[
        OPLabel(T(@"把你砸壳的 Minecraft IPA 打上「去掉 Ore UI」补丁，再重新打包。"),
                OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor()),
        [self sectionTitle:T(@"说明")],
        [self bullet:T(@"• 处理全程在本机完成，不联网、不上传；只有检查更新/下载更新时会访问 GitHub")],
        [self bullet:T(@"• 修改游戏二进制可能违反使用条款，仅供学习研究")],
        [self sectionTitle:T(@"安装")],
        [self bullet:T(@"• 不需要越狱：在未越狱的 iPhone / iPad 上用你自己的证书重签后即可安装")],
        [self bullet:T(@"• 已装 TrollStore 的设备，也可以直接安装这个未签名包")],
        [self sectionTitle:T(@"注意")],
        [self bullet:T(@"• 注入模式会额外放入 3 个 dylib（HyniSign 已实测可在未越狱设备登录 Xbox），重签时要连它们一起签")],
        [self bullet:T(@"• 支持网易版 Minecraft（已实测；封号后果自负）")],
        note,
    ]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10.0;
    [content setCustomSpacing:6.0 afterView:content.arrangedSubviews[0]];
    [content setCustomSpacing:16.0 afterView:content.arrangedSubviews[3]];
    [content setCustomSpacing:16.0 afterView:content.arrangedSubviews[6]];
    [content setCustomSpacing:16.0 afterView:content.arrangedSubviews[9]];
    self.contentStack = content;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    if (classic) {
        content.layoutMargins = UIEdgeInsetsMake(16, 16, 16, 16);
        content.layoutMarginsRelativeArrangement = YES;
    }
    [scroll addSubview:content];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    UIButton *done = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [done setTitle:T(@"完成") forState:UIControlStateNormal];
    if (classic) {
        [done setTitleColor:OPAccentColor() forState:UIControlStateNormal];
        done.backgroundColor = [UIColor clearColor];
        done.layer.borderWidth = 1.0;
        done.layer.borderColor = OPAccentColor().CGColor;
    } else {
        [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        done.backgroundColor = OPAccentColor();
    }
    done.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(done);
    done.layer.cornerRadius = 12.0;
    done.clipsToBounds = YES;
    [done addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    done.translatesAutoresizingMaskIntoConstraints = NO;
    done.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [done.heightAnchor constraintGreaterThanOrEqualToConstant:48.0].active = YES;
    OPApplyModernButtonStyle(done, !classic, 48.0);
    done.titleLabel.numberOfLines = 1;
    self.doneButton = done;

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:@[title, sub, scroll, done]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [box setCustomSpacing:2.0 afterView:title];
    [box setCustomSpacing:14.0 afterView:sub];
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:120],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    if (self.traitCollection.userInterfaceIdiom != UIUserInterfaceIdiomPad) return;

    CGFloat width = 480.0;
    if (self.view.window) {
        width = MIN(width, CGRectGetWidth(self.view.window.bounds) - 40.0);
    }
    if (width < 320.0) width = 320.0;
    const CGFloat contentWidth = width - 40.0;
    CGSize titleFit = [self.titleLabel sizeThatFits:CGSizeMake(contentWidth, CGFLOAT_MAX)];
    CGSize subFit = [self.subLabel sizeThatFits:CGSizeMake(contentWidth, CGFLOAT_MAX)];
    CGSize contentFit = [self.contentStack systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                          withHorizontalFittingPriority:UILayoutPriorityRequired
                                                verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGSize doneFit = [self.doneButton systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                         withHorizontalFittingPriority:UILayoutPriorityRequired
                                               verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = 20.0 + titleFit.height + 2.0 + subFit.height + 14.0
        + MAX(contentFit.height, 120.0) + 12.0 + doneFit.height + 16.0;
    if (@available(iOS 11.0, *)) {
        if (self.view.window) {
            CGFloat maxHeight = CGRectGetHeight(self.view.window.bounds) - 80.0;
            if (maxHeight > 300.0) height = MIN(height, maxHeight);
        }
    }
    self.preferredContentSize = CGSizeMake(width, height);
}

- (void)doneTapped
{
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface OPShareImportSheet : UIViewController
@property (nonatomic, strong) UIStackView *contentStack;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UIButton *doneButton;
@end

@implementation OPShareImportSheet

- (void)viewDidLoad
{
    [super viewDidLoad];
    BOOL classic = !OPModernUIEnabled();
    self.view.backgroundColor = classic ? OPGroupedBG() : OPCardBG();

    UILabel *title = OPLabel(T(@"从其他 App 分享导入"),
                             OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    self.titleLabel = title;

    UIButton *done = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [done setTitle:T(@"完成") forState:UIControlStateNormal];
    if (classic) {
        [done setTitleColor:OPAccentColor() forState:UIControlStateNormal];
        done.backgroundColor = [UIColor clearColor];
        done.layer.borderWidth = 1.0;
        done.layer.borderColor = OPAccentColor().CGColor;
    } else {
        [done setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        done.backgroundColor = OPAccentColor();
    }
    done.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(done);
    done.titleLabel.numberOfLines = 1;
    done.layer.cornerRadius = 12.0;
    done.clipsToBounds = YES;
    [done addTarget:self action:@selector(doneTapped) forControlEvents:UIControlEventTouchUpInside];
    done.translatesAutoresizingMaskIntoConstraints = NO;
    done.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [done.heightAnchor constraintGreaterThanOrEqualToConstant:48.0].active = YES;
    OPApplyModernButtonStyle(done, !classic, 48.0);
    self.doneButton = done;

    UILabel *message = OPLabel(@"在「文件」App 里长按 .ipa → 点「分享」→ 在列表里选「去OreUI打包」。\n\n导入后会自动选中它，回到这里点「开始处理」就行。",
                                OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor());
    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:@[message]];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10.0;
    self.contentStack = content;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    if (classic) {
        content.layoutMargins = UIEdgeInsetsMake(16, 16, 16, 16);
        content.layoutMarginsRelativeArrangement = YES;
    }
    [scroll addSubview:content];
    content.translatesAutoresizingMaskIntoConstraints = NO;
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:@[title, scroll, done]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:60],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    if (self.traitCollection.userInterfaceIdiom != UIUserInterfaceIdiomPad) return;

    CGFloat width = 480.0;
    if (self.view.window) {
        width = MIN(width, CGRectGetWidth(self.view.window.bounds) - 40.0);
    }
    if (width < 320.0) width = 320.0;
    const CGFloat contentWidth = width - 40.0;
    CGSize titleFit = [self.titleLabel sizeThatFits:CGSizeMake(contentWidth, CGFLOAT_MAX)];
    CGSize contentFit = [self.contentStack systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                          withHorizontalFittingPriority:UILayoutPriorityRequired
                                                verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGSize doneFit = [self.doneButton systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                         withHorizontalFittingPriority:UILayoutPriorityRequired
                                               verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = 20.0 + titleFit.height + 12.0 + MAX(contentFit.height, 60.0)
        + 12.0 + doneFit.height + 16.0;
    if (@available(iOS 11.0, *)) {
        if (self.view.window) {
            CGFloat maxHeight = CGRectGetHeight(self.view.window.bounds) - 80.0;
            if (maxHeight > 300.0) height = MIN(height, maxHeight);
        }
    }
    self.preferredContentSize = CGSizeMake(width, height);
}

- (void)doneTapped
{
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

@interface OPChoiceItem : NSObject
@property (nonatomic, copy) NSString *title;
@property (nonatomic, assign) BOOL selected;
@property (nonatomic, assign) BOOL destructive;
@property (nonatomic, copy) void (^action)(void);
@end

@implementation OPChoiceItem
@end

@interface OPChoiceRow : UIControl
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *checkLabel;
@end

@implementation OPChoiceRow
{
    UIView *_selectionView;
}

- (instancetype)initWithItem:(OPChoiceItem *)item
{
    self = [super initWithFrame:CGRectZero];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    UIColor *titleColor = item.destructive ? OPRedColor()
        : (item.selected ? OPAccentColor() : OPLabelColor());
    _titleLabel = OPLabel(item.title, OPFont(UIFontTextStyleBody,
                                             item.selected ? UIFontWeightSemibold : UIFontWeightRegular),
                          titleColor);
    _titleLabel.numberOfLines = 0;
    _checkLabel = OPLabel(item.selected ? @"✓" : @"",
                          OPFont(UIFontTextStyleBody, UIFontWeightSemibold), OPAccentColor());
    _checkLabel.textAlignment = NSTextAlignmentRight;
    _checkLabel.translatesAutoresizingMaskIntoConstraints = NO;
    [_checkLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    _selectionView = [[UIView alloc] init];
    _selectionView.translatesAutoresizingMaskIntoConstraints = NO;
    _selectionView.backgroundColor = [OPAccentColor() colorWithAlphaComponent:0.10];
    _selectionView.layer.cornerRadius = 11.0;
    if (@available(iOS 13.0, *)) _selectionView.layer.cornerCurve = @"continuous";
    _selectionView.userInteractionEnabled = NO;   /* 选中底色不能截走行点击 */
    _selectionView.hidden = !item.selected;

    [self addSubview:_selectionView];
    [self addSubview:_titleLabel];
    [self addSubview:_checkLabel];
    [NSLayoutConstraint activateConstraints:@[
        [_selectionView.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_selectionView.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_selectionView.topAnchor constraintEqualToAnchor:self.topAnchor constant:4.0],
        [_selectionView.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-4.0],
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor constant:14.0],
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:14.0],
        [_titleLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-14.0],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_checkLabel.leadingAnchor constant:-12.0],
        [_checkLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor constant:-14.0],
        [_checkLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:48.0],
    ]];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton |
        (item.selected ? UIAccessibilityTraitSelected : 0);
    self.accessibilityLabel = item.title;
    return self;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1.0;
}
@end

@interface OPChoiceSheet : UIViewController
@property (nonatomic, copy) NSString *sheetTitle;
@property (nonatomic, copy) NSString *sheetMessage;
@property (nonatomic, copy) NSString *sheetSymbolName;
@property (nonatomic, copy) NSArray<OPChoiceItem *> *items;
@property (nonatomic, strong) UILabel *titleLabel;
@property (nonatomic, strong) UILabel *messageLabel;
@property (nonatomic, strong) UIView *headerView;
@property (nonatomic, strong) UIStackView *optionsStack;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, copy) void (^onCancel)(void);
@end

@implementation OPChoiceSheet
{
    BOOL _closed;
}

- (UIView *)hairline
{
    UIView *v = [[UIView alloc] init];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = OPSeparatorColor();
    [v.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return v;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = OPGroupedBG();

    UILabel *title = OPLabel(self.sheetTitle ?: @"",
                             OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    self.titleLabel = title;
    UILabel *message = OPLabel(self.sheetMessage ?: @"",
                               OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular),
                               OPSecondaryLabelColor());
    self.messageLabel = message;

    UIStackView *titleStack = [[UIStackView alloc] initWithArrangedSubviews:
        (self.sheetMessage.length > 0 ? @[title, message] : @[title])];
    titleStack.axis = UILayoutConstraintAxisVertical;
    titleStack.spacing = 3.0;
    titleStack.translatesAutoresizingMaskIntoConstraints = NO;

    UIView *iconBox = OPIconBadge(self.sheetSymbolName, OPAccentColor(), 46.0, 14.0);
    UIView *header = titleStack;
    if (iconBox) {
        UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[iconBox, titleStack]];
        row.axis = UILayoutConstraintAxisHorizontal;
        row.alignment = UIStackViewAlignmentCenter;
        row.spacing = 14.0;
        row.translatesAutoresizingMaskIntoConstraints = NO;
        header = row;
    }
    self.headerView = header;

    UIStackView *list = [[UIStackView alloc] init];
    list.axis = UILayoutConstraintAxisVertical;
    list.spacing = 0.0;
    list.translatesAutoresizingMaskIntoConstraints = NO;
    self.optionsStack = list;
    for (NSUInteger i = 0; i < self.items.count; i++) {
        OPChoiceItem *item = self.items[i];
        OPChoiceRow *row = [[OPChoiceRow alloc] initWithItem:item];
        row.tag = (NSInteger)i;
        [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
        if (i > 0) [list addArrangedSubview:[self hairline]];
        [list addArrangedSubview:row];
    }
    UIView *card = OPCard(list);

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    [scroll addSubview:card];
    [NSLayoutConstraint activateConstraints:@[
        [card.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [card.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [card.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [card.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [card.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    UIButton *cancel = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [cancel setTitle:T(@"取消") forState:UIControlStateNormal];
    [cancel setTitleColor:OPAccentColor() forState:UIControlStateNormal];
    cancel.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(cancel);
    cancel.titleLabel.numberOfLines = 1;
    cancel.backgroundColor = OPCardBG();
    cancel.layer.cornerRadius = 14.0;
    if (@available(iOS 13.0, *)) cancel.layer.cornerCurve = @"continuous";
    [cancel addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    cancel.translatesAutoresizingMaskIntoConstraints = NO;
    cancel.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [cancel.heightAnchor constraintGreaterThanOrEqualToConstant:48.0].active = YES;
    OPApplyModernButtonStyle(cancel, NO, 48.0);
    self.cancelButton = cancel;

    NSMutableArray<UIView *> *boxItems = [NSMutableArray arrayWithObjects:header, scroll, nil];
    [boxItems addObject:cancel];
    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:boxItems];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [box setCustomSpacing:14.0 afterView:header];
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:80],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    if (self.traitCollection.userInterfaceIdiom != UIUserInterfaceIdiomPad) return;

    CGFloat width = 480.0;
    if (self.view.window) width = MIN(width, CGRectGetWidth(self.view.window.bounds) - 40.0);
    if (width < 320.0) width = 320.0;
    const CGFloat contentWidth = width - 40.0;
    CGSize headerFit = [self.headerView systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                           withHorizontalFittingPriority:UILayoutPriorityRequired
                                                 verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    const CGFloat cardInset = OPCardInset();
    CGSize optionsFit = [self.optionsStack systemLayoutSizeFittingSize:CGSizeMake(contentWidth - cardInset * 2.0, UILayoutFittingCompressedSize.height)
                                              withHorizontalFittingPriority:UILayoutPriorityRequired
                                                    verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGSize cancelFit = [self.cancelButton systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                               withHorizontalFittingPriority:UILayoutPriorityRequired
                                                     verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat height = 20.0 + headerFit.height + 14.0;
    height += MAX(optionsFit.height + cardInset * 2.0, 80.0) + 12.0 + cancelFit.height + 16.0;
    if (@available(iOS 11.0, *)) {
        if (self.view.window) {
            CGFloat maxHeight = CGRectGetHeight(self.view.window.bounds) - 80.0;
            if (maxHeight > 300.0) height = MIN(height, maxHeight);
        }
    }
    self.preferredContentSize = CGSizeMake(width, height);
}

- (void)rowTapped:(OPChoiceRow *)row
{
    if (_closed) return;
    if (row.tag < 0 || (NSUInteger)row.tag >= self.items.count) return;
    _closed = YES;
    OPChoiceItem *item = self.items[(NSUInteger)row.tag];
    void (^action)(void) = item.action;
    [self dismissViewControllerAnimated:YES completion:^{
        if (action) action();
    }];
}

- (void)cancelTapped
{
    if (_closed) return;
    _closed = YES;
    void (^cb)(void) = self.onCancel;
    [self dismissViewControllerAnimated:YES completion:^{
        if (cb) cb();
    }];
}
@end

/* ------------------------------------------------------------------ */
/* 通用确认弹窗：清理日志等不可恢复操作                                  */
/* ------------------------------------------------------------------ */

@interface OPConfirmSheet : UIViewController
@property (nonatomic, copy) NSString *sheetTitle;
@property (nonatomic, copy) NSString *sheetMessage;
@property (nonatomic, copy) NSString *confirmTitle;
@property (nonatomic, copy) NSString *cancelTitle;
@property (nonatomic, copy) NSString *sheetSymbolName;
@property (nonatomic, assign) BOOL destructive;
@property (nonatomic, copy) void (^confirmAction)(void);
@property (nonatomic, strong) UIButton *confirmButton;
@property (nonatomic, strong) UIButton *cancelButton;
@property (nonatomic, strong) UIView *cardView;
@property (nonatomic, strong) UIStackView *bodyStack;
@property (nonatomic, strong) NSLayoutConstraint *bodyHeightConstraint;
@property (nonatomic, strong) NSLayoutConstraint *cardWidthConstraint;
@end

@implementation OPConfirmSheet
{
    BOOL _closed;
}

- (UIButton *)buttonWithTitle:(NSString *)title primary:(BOOL)primary height:(CGFloat)height
{
    UIButton *b = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [b setTitle:title forState:UIControlStateNormal];
    OPConfigureButtonTitle(b);
    b.titleLabel.numberOfLines = 1;
    b.layer.cornerRadius = 14.0;
    if (@available(iOS 13.0, *)) b.layer.cornerCurve = @"continuous";
    b.clipsToBounds = YES;
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:height].active = YES;

    if (primary) {
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
        b.backgroundColor = self.destructive ? OPRedColor() : OPAccentColor();
    } else {
        [b setTitleColor:OPAccentColor() forState:UIControlStateNormal];
        b.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
        b.backgroundColor = OPCardBG();
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = [OPAccentColor() colorWithAlphaComponent:0.30].CGColor;
    }
    OPApplyModernButtonStyle(b, primary, height);
    return b;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = [UIColor colorWithWhite:0.0 alpha:0.38];
    self.view.accessibilityViewIsModal = YES;

    NSMutableArray<UIView *> *bodyItems = [NSMutableArray array];
    UIView *iconBox = OPIconBadge(self.sheetSymbolName,
                                  self.destructive ? OPRedColor() : OPAccentColor(),
                                  58.0, 18.0);
    if (iconBox) [bodyItems addObject:iconBox];

    UILabel *title = OPLabel(self.sheetTitle ?: @"",
                             OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    title.textAlignment = NSTextAlignmentCenter;
    [bodyItems addObject:title];

    UILabel *message = nil;
    if (self.sheetMessage.length > 0) {
        message = OPLabel(self.sheetMessage, OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular),
                           OPSecondaryLabelColor());
        message.textAlignment = NSTextAlignmentCenter;
        [bodyItems addObject:message];
    }

    UIStackView *body = [[UIStackView alloc] initWithArrangedSubviews:bodyItems];
    body.axis = UILayoutConstraintAxisVertical;
    body.alignment = UIStackViewAlignmentCenter;
    body.spacing = 10.0;
    body.translatesAutoresizingMaskIntoConstraints = NO;
    if (iconBox) [body setCustomSpacing:14.0 afterView:iconBox];
    if (message) [body setCustomSpacing:6.0 afterView:title];
    [title.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;
    if (message) [message.widthAnchor constraintEqualToAnchor:body.widthAnchor].active = YES;

    UIButton *confirm = [self buttonWithTitle:self.confirmTitle ?: T(@"好")
                                       primary:YES height:50.0];
    [confirm addTarget:self action:@selector(confirmTapped) forControlEvents:UIControlEventTouchUpInside];
    self.confirmButton = confirm;

    UIButton *cancel = [self buttonWithTitle:self.cancelTitle ?: T(@"取消")
                                      primary:NO height:48.0];
    [cancel addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    self.cancelButton = cancel;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = NO;
    scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentNever;
    [scroll addSubview:body];
    [NSLayoutConstraint activateConstraints:@[
        [body.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [body.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [body.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [body.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [body.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];
    self.bodyStack = body;
    self.bodyHeightConstraint = [scroll.heightAnchor constraintEqualToConstant:0.0];

    UIView *card = [[UIView alloc] init];
    card.translatesAutoresizingMaskIntoConstraints = NO;
    card.backgroundColor = OPCardBG();
    card.layer.cornerRadius = 16.0;
    if (OPModernUIEnabled()) {
        card.layer.cornerRadius = 20.0;
        card.layer.shadowColor = [UIColor blackColor].CGColor;
        card.layer.shadowOpacity = 0.20;
        card.layer.shadowRadius = 24.0;
        card.layer.shadowOffset = CGSizeMake(0, 10);
    }
    if (@available(iOS 13.0, *)) card.layer.cornerCurve = @"continuous";
    [card addSubview:scroll];
    [card addSubview:confirm];
    [card addSubview:cancel];
    [self.view addSubview:card];
    self.cardView = card;

    NSLayoutConstraint *cardWidth = [card.widthAnchor constraintEqualToConstant:380.0];
    cardWidth.priority = 999.0;
    self.cardWidthConstraint = cardWidth;
    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        cardWidth,
        self.bodyHeightConstraint,
        [card.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
        [card.centerYAnchor constraintEqualToAnchor:safe.centerYAnchor],
        [card.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:20.0],
        [card.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-20.0],
        [card.topAnchor constraintGreaterThanOrEqualToAnchor:safe.topAnchor constant:20.0],
        [card.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-20.0],
        [scroll.topAnchor constraintEqualToAnchor:card.topAnchor constant:22.0],
        [scroll.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22.0],
        [scroll.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22.0],
        [confirm.topAnchor constraintEqualToAnchor:scroll.bottomAnchor constant:18.0],
        [confirm.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22.0],
        [confirm.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22.0],
        [cancel.topAnchor constraintEqualToAnchor:confirm.bottomAnchor constant:10.0],
        [cancel.leadingAnchor constraintEqualToAnchor:card.leadingAnchor constant:22.0],
        [cancel.trailingAnchor constraintEqualToAnchor:card.trailingAnchor constant:-22.0],
        [cancel.bottomAnchor constraintEqualToAnchor:card.bottomAnchor constant:-20.0],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    CGFloat viewWidth = CGRectGetWidth(self.view.bounds);
    CGFloat width = MIN(380.0, MAX(0.0, viewWidth - 40.0));
    CGFloat contentWidth = MAX(0.0, width - 44.0);
    if (contentWidth <= 0.0 || !self.bodyStack) return;

    CGSize bodyFit = [self.bodyStack systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                        withHorizontalFittingPriority:UILayoutPriorityRequired
                                              verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGSize confirmFit = [self.confirmButton systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                              withHorizontalFittingPriority:UILayoutPriorityRequired
                                                    verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGSize cancelFit = [self.cancelButton systemLayoutSizeFittingSize:CGSizeMake(contentWidth, UILayoutFittingCompressedSize.height)
                                             withHorizontalFittingPriority:UILayoutPriorityRequired
                                                   verticalFittingPriority:UILayoutPriorityFittingSizeLevel];
    CGFloat available = CGRectGetHeight(self.view.safeAreaLayoutGuide.layoutFrame) - 40.0;
    CGFloat fixed = 22.0 + 18.0 + confirmFit.height + 10.0 + cancelFit.height + 20.0;
    CGFloat bodyHeight = available > fixed ? MIN(bodyFit.height, available - fixed) : bodyFit.height;
    if (fabs(self.cardWidthConstraint.constant - width) > 0.5 ||
        fabs(self.bodyHeightConstraint.constant - bodyHeight) > 0.5) {
        self.cardWidthConstraint.constant = width;
        self.bodyHeightConstraint.constant = bodyHeight;
        [self.view setNeedsLayout];
    }
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (OPModernUIEnabled()) {
        if (OPReduceMotionEnabled()) return;
        UIView *card = self.cardView;
        if (!card) return;
        card.transform = CGAffineTransformMakeScale(0.97, 0.97);
        [UIView animateWithDuration:0.34
                              delay:0
             usingSpringWithDamping:0.78
              initialSpringVelocity:0.35
                            options:(UIViewAnimationOptionBeginFromCurrentState |
                                     UIViewAnimationOptionAllowUserInteraction)
                         animations:^{
            card.transform = CGAffineTransformIdentity;
        } completion:nil];
    }
}

- (void)confirmTapped
{
    if (_closed) return;
    _closed = YES;
    void (^action)(void) = self.confirmAction;
    [self dismissViewControllerAnimated:YES completion:^{
        if (action) action();
    }];
}

- (void)cancelTapped
{
    if (_closed) return;
    _closed = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}

- (BOOL)accessibilityPerformEscape
{
    [self cancelTapped];
    return YES;
}
@end

@interface OPViewController : UIViewController <OPEngineDelegate, UIDocumentPickerDelegate>
@end

@interface OPViewController ()
@property (nonatomic, strong) UIScrollView *scroll;
@property (nonatomic, strong) UIStackView *stack;
@property (nonatomic, strong) UIStackView *fileList;
@property (nonatomic, strong) UIScrollView *fileScroll;
@property (nonatomic, strong) NSLayoutConstraint *fileListMaxHeightConstraint;
@property (nonatomic, strong) UILabel *emptyLabel;
@property (nonatomic, strong) UILabel *statusLabel;
@property (nonatomic, strong) UIProgressView *progress;
@property (nonatomic, strong) UITextView *logView;
@property (nonatomic, strong) UIButton *startButton;
@property (nonatomic, strong) UIButton *classicStartButton;
@property (nonatomic, strong) UIButton *detectButton;
@property (nonatomic, strong) OPDropZone *dropZone;
@property (nonatomic, strong) OPSettingRow *bundleIDRow;
@property (nonatomic, strong) OPSettingRow *compressionRow;
@property (nonatomic, strong) UISegmentedControl *modeControl;
@property (nonatomic, strong) UIStackView *modeContainer;
@property (nonatomic, strong) UIStackView *modeButtons;
@property (nonatomic, strong) UIButton *modeNormalButton;
@property (nonatomic, strong) UIButton *modeInjectButton;
@property (nonatomic, strong) UIButton *modeShaderButton;
@property (nonatomic, strong) UILabel *modeHint;
@property (nonatomic, strong) OPSettingRow *shaderPackRow;
@property (nonatomic, copy) NSString *shaderPackPath;
@property (nonatomic, copy) NSString *shaderPackSourcePath;
@property (nonatomic, copy) NSString *pendingShaderPackImportPath;
@property (nonatomic, assign) NSInteger pickerKind;   /* 0 = IPA, 1 = shader pack */
@property (nonatomic, strong) NSArray<NSString *> *files;
@property (nonatomic, strong) NSString *selectedPath;
@property (nonatomic, strong) NSMutableString *logText;
@property (nonatomic, assign) BOOL busy;
@property (nonatomic, strong) NSMutableArray<OPFileRow *> *rows;
@property (nonatomic, strong) NSArray<NSString *> *demoFiles;
@property (nonatomic, copy) NSArray<NSString *> *presetFiles;
@property (nonatomic, copy) NSString *presetSelectedPath;
@property (nonatomic, assign) BOOL suppressUpdateCheck;
@property (nonatomic, weak) OPFileRow *openRow;
@property (nonatomic, copy) NSString *pendingImport;
@property (nonatomic, assign) BOOL selecting;
@property (nonatomic, assign) NSUInteger selectionTransitionID;
@property (nonatomic, assign) BOOL batchRunning;
@property (nonatomic, assign) NSUInteger batchIndex;
@property (nonatomic, assign) NSUInteger batchTotal;
@property (nonatomic, assign) unsigned long long batchWeightTotal;
@property (nonatomic, assign) unsigned long long batchWeightDone;
@property (nonatomic, assign) unsigned long long batchWeightCurrent;
@property (nonatomic, assign) int lastProgressBucket;
@property (nonatomic, assign) BOOL cancelling;
@property (nonatomic, assign) BOOL progressTracking;
@property (nonatomic, assign) CFAbsoluteTime progressStartTime;
@property (nonatomic, assign) NSTimeInterval smoothedETA;
@property (nonatomic, assign) NSInteger lastAnnouncedProgressBucket;
@property (nonatomic, assign) float lastProgressValue;
@property (nonatomic, copy) NSString *progressContextText;
@property (nonatomic, copy) NSString *progressStepText;
@property (nonatomic, copy) NSString *progressTimeText;
@property (nonatomic, strong) NSTimer *progressTimer;
@property (nonatomic, strong) NSMutableSet<NSString *> *selection;
@property (nonatomic, strong) UIBarButtonItem *selectItem;
@property (nonatomic, strong) UIBarButtonItem *selectDoneItem;
@property (nonatomic, strong) UIBarButtonItem *refreshItem;
@property (nonatomic, strong) UIBarButtonItem *cancelItem;
@property (nonatomic, strong) UIBarButtonItem *languageItem;
@property (nonatomic, strong) UIView *batchBar;
@property (nonatomic, strong) UIStackView *batchRow;
@property (nonatomic, strong) UIStackView *batchButtonRow;
@property (nonatomic, strong) UILabel *batchLabel;
@property (nonatomic, strong) UIButton *batchProcessButton;
@property (nonatomic, strong) UIButton *batchDeleteButton;
@property (nonatomic, strong) UIView *workflowBar;
@property (nonatomic, strong) UIStackView *workflowRow;
@property (nonatomic, strong) UILabel *workflowLabel;
@property (nonatomic, strong) UISwitch *debugSwitch;
@property (nonatomic, strong) OPLinkRow *debugShareButton;
@property (nonatomic, strong) OPLinkRow *debugClearButton;
@property (nonatomic, strong) UIView *headerBox;
@property (nonatomic, strong) UIView *importCard;
@property (nonatomic, strong) UIView *actionCard;
@property (nonatomic, strong) UILabel *importHeadLabel;
@property (nonatomic, strong) UILabel *actionHeadLabel;
@property (nonatomic, strong) UILabel *debugHeadLabel;
@property (nonatomic, strong) UILabel *creditsHeadLabel;
@property (nonatomic, strong) UILabel *resourceHeadLabel;
@property (nonatomic, strong) UILabel *settingsHeadLabel;
- (void)downloadedUpdate:(NSString *)path error:(NSError *)error version:(NSString *)version
                  digest:(NSString *)digest;
- (OPChoiceSheet *)languageSheet;
- (OPConfirmSheet *)clearLogSheet;
- (void)rebuildInterfacePreservingSelection;
- (void)modernUIToggled;
- (void)buildWorkflowBar;
- (void)updateWorkflowBarLayoutForContentSize;
- (void)accessibilityDisplayChanged;
@property (nonatomic, strong) UIView *debugCard;
@property (nonatomic, strong) UIView *creditsCard;
@property (nonatomic, strong) UIView *resourceCard;
@property (nonatomic, strong) UIView *settingsCard;
@property (nonatomic, strong) UISwitch *modernUISwitch;
@property (nonatomic, strong) UIStackView *creditsLinksBox;
@property (nonatomic, strong) OPLinkRow *creditsToggleRow;
@property (nonatomic, assign) BOOL creditsExpanded;
@property (nonatomic, strong) OPSettingRow *logHeader;
@property (nonatomic, strong) NSLayoutConstraint *logHeightConstraint;
@property (nonatomic, assign) BOOL logExpanded;
@property (nonatomic, assign) NSUInteger logCount;
@property (nonatomic, strong) NSLayoutConstraint *maxWidthConstraint;
@property (nonatomic, strong) NSLayoutConstraint *contentWidthConstraint;
@property (nonatomic, copy) NSString *customBundleID;
@end

/* ------------------------------------------------------------------ */

@implementation OPLinkRow

- (instancetype)initWithFrame:(CGRect)frame
{
    self = [super initWithFrame:frame];
    if (!self) return nil;
    self.translatesAutoresizingMaskIntoConstraints = NO;

    _titleLabel = OPLabel(@"", OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPAccentColor());
    _chevronLabel = OPLabel(@"›", OPFont(UIFontTextStyleBody, UIFontWeightRegular), OPSecondaryLabelColor());
    _chevronLabel.textAlignment = NSTextAlignmentRight;
    [_chevronLabel setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];

    [self addSubview:_titleLabel];
    [self addSubview:_chevronLabel];
    _chevronLabel.translatesAutoresizingMaskIntoConstraints = NO;

    [NSLayoutConstraint activateConstraints:@[
        [_titleLabel.leadingAnchor constraintEqualToAnchor:self.leadingAnchor],
        [_titleLabel.topAnchor constraintEqualToAnchor:self.topAnchor constant:10],
        [_titleLabel.bottomAnchor constraintEqualToAnchor:self.bottomAnchor constant:-10],
        [_titleLabel.trailingAnchor constraintLessThanOrEqualToAnchor:_chevronLabel.leadingAnchor constant:-8],
        [_chevronLabel.trailingAnchor constraintEqualToAnchor:self.trailingAnchor],
        [_chevronLabel.centerYAnchor constraintEqualToAnchor:self.centerYAnchor],
        [self.heightAnchor constraintGreaterThanOrEqualToConstant:44],
    ]];
    self.isAccessibilityElement = YES;
    self.accessibilityTraits = UIAccessibilityTraitButton;
    return self;
}

- (NSString *)accessibilityLabel
{
    return self.titleLabel.text;
}

- (void)setHighlighted:(BOOL)highlighted
{
    [super setHighlighted:highlighted];
    self.alpha = highlighted ? 0.5 : 1.0;
}

@end


/* ------------------------------------------------------------------ */
/* GitHub 入口 + 更新检查                                              */
/* ------------------------------------------------------------------ */

#define OP_REPO_URL   @"https://github.com/Xiaobumoxie/oreui-patcher-ios"
#define OP_LATEST_API @"https://api.github.com/repos/Xiaobumoxie/oreui-patcher-ios/releases/latest"

static NSInteger OPVersionComponent(NSString *v, NSUInteger idx)
{
    NSString *s = [v stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
    if ([s hasPrefix:@"v"] || [s hasPrefix:@"V"]) s = [s substringFromIndex:1];
    NSArray *parts = [s componentsSeparatedByString:@"."];
    if (idx >= parts.count) return 0;
    return [parts[idx] integerValue];
}

static BOOL OPVersionIsNewer(NSString *remote, NSString *local)
{
    for (NSUInteger i = 0; i < 4; i++) {
        NSInteger a = OPVersionComponent(remote, i);
        NSInteger b = OPVersionComponent(local, i);
        if (a > b) return YES;
        if (a < b) return NO;
    }
    return NO;
}

/* Keep generated fallback filenames inside Documents/Updates even if a remote
   tag (used only when the asset name is unusable) contains path separators. */
static NSString *OPSafeFilenameComponent(NSString *input)
{
    if (![input isKindOfClass:[NSString class]] || input.length == 0) return @"update";
    NSMutableCharacterSet *allowed = [[NSCharacterSet alphanumericCharacterSet] mutableCopy];
    [allowed addCharactersInString:@".-_"];
    NSString *out = [[input componentsSeparatedByCharactersInSet:[allowed invertedSet]]
                     componentsJoinedByString:@"_"];
    while ([out hasPrefix:@"."]) out = [out substringFromIndex:1];
    if (out.length == 0) out = @"update";
    if (out.length > 64) out = [out substringToIndex:64];
    return out;
}

static NSString *OPNormalizeSHA256(NSString *digest)
{
    if (![digest isKindOfClass:[NSString class]] || digest.length == 0) return nil;
    NSString *s = digest.lowercaseString;
    if ([s hasPrefix:@"sha256:"]) s = [s substringFromIndex:7];
    if (s.length != 64) return nil;
    NSCharacterSet *nonHex = [[NSCharacterSet characterSetWithCharactersInString:@"0123456789abcdef"] invertedSet];
    if ([s rangeOfCharacterFromSet:nonHex].location != NSNotFound) return nil;
    return s;
}

static NSString *OPSHA256File(NSString *path)
{
    FILE *f = fopen(path.fileSystemRepresentation, "rb");
    if (!f) return nil;
    CC_SHA256_CTX ctx;
    CC_SHA256_Init(&ctx);
    uint8_t *buf = malloc(1u << 20);
    if (!buf) { fclose(f); return nil; }
    size_t got;
    BOOL ok = YES;
    while ((got = fread(buf, 1, 1u << 20, f)) > 0) {
        CC_SHA256_Update(&ctx, buf, (CC_LONG)got);
    }
    if (ferror(f)) ok = NO;
    free(buf);
    fclose(f);
    if (!ok) return nil;
    unsigned char digest[CC_SHA256_DIGEST_LENGTH];
    CC_SHA256_Final(digest, &ctx);
    NSMutableString *hex = [NSMutableString stringWithCapacity:CC_SHA256_DIGEST_LENGTH * 2];
    for (int i = 0; i < CC_SHA256_DIGEST_LENGTH; i++) {
        [hex appendFormat:@"%02x", digest[i]];
    }
    return hex;
}

/* 更新检查只信任 GitHub 的 HTTPS 发布地址；重定向也要经过同一套白名单。 */
static BOOL OPIsTrustedUpdateURL(NSString *urlString)
{
    NSURL *url = [NSURL URLWithString:urlString ?: @""];
    if (!url) return NO;
    if (![url.scheme.lowercaseString isEqualToString:@"https"]) return NO;
    if (url.host.length == 0) return NO;
    if (url.user.length > 0 || url.password.length > 0) return NO;
    if (url.port && url.port.integerValue != 443) return NO;
    NSString *host = url.host.lowercaseString;
    if ([host isEqualToString:@"github.com"] || [host isEqualToString:@"www.github.com"]) {
        NSString *path = url.path.lowercaseString;
        return [path hasPrefix:@"/xiaobumoxie/oreui-patcher-ios/releases/download/"];
    }
    if ([host isEqualToString:@"objects.githubusercontent.com"] ||
        [host isEqualToString:@"release-assets.githubusercontent.com"] ||
        [host isEqualToString:@"github-releases.githubusercontent.com"]) {
        return YES;
    }
    return NO;
}

/* Parse the GitHub /releases/latest payload defensively. A malformed or
   rate-limited response must never crash an update check on app launch. */
static BOOL OPParseLatestRelease(NSDictionary *json,
                                 NSString **tagOut,
                                 NSString **bodyOut,
                                 NSString **downloadOut,
                                 NSString **digestOut)
{
    if (![json isKindOfClass:[NSDictionary class]]) return NO;
    id tagObject = json[@"tag_name"];
    if (![tagObject isKindOfClass:[NSString class]] || [(NSString *)tagObject length] == 0) return NO;
    NSString *tag = tagObject;
    NSString *body = [json[@"body"] isKindOfClass:[NSString class]] ? json[@"body"] : @"";
    NSString *shown = [tag hasPrefix:@"v"] || [tag hasPrefix:@"V"] ? [tag substringFromIndex:1] : tag;

    NSString *download = nil;
    NSString *firstName = nil;
    NSString *digest = nil;
    NSString *firstDigest = nil;
    id assetsObject = json[@"assets"];
    if ([assetsObject isKindOfClass:[NSArray class]]) {
        for (id object in (NSArray *)assetsObject) {
            if (![object isKindOfClass:[NSDictionary class]]) continue;
            NSDictionary *asset = object;
            id nameObject = asset[@"name"];
            id urlObject = asset[@"browser_download_url"];
            if (![nameObject isKindOfClass:[NSString class]] ||
                ![urlObject isKindOfClass:[NSString class]]) continue;
            NSString *name = nameObject;
            if (![name.lowercaseString hasSuffix:@".ipa"]) continue;
            NSString *url = urlObject;
            if (!OPIsTrustedUpdateURL(url)) continue;
            NSString *candidateDigest = OPNormalizeSHA256(asset[@"digest"]);
            if (candidateDigest.length == 0) continue;
            if (firstName.length == 0) { firstName = url; firstDigest = candidateDigest; }
            if (shown.length && [name rangeOfString:shown options:NSCaseInsensitiveSearch].location != NSNotFound) {
                download = url;
                digest = candidateDigest;
                break;
            }
        }
    }
    if (download.length == 0) { download = firstName; digest = firstDigest; }
    if (tagOut) *tagOut = tag;
    if (bodyOut) *bodyOut = body;
    if (downloadOut) *downloadOut = download;
    if (digestOut) *digestOut = digest;
    return YES;
}

/* Downloaded updates live in Documents/Updates while they wait to be installed.
   A sidecar records the version they install; once the app has actually been
   updated to that version (or newer), the first launch removes the installer. */
static void OPCleanupInstalledUpdates(void)
{
    NSString *dir = [OPDocumentsPath() stringByAppendingPathComponent:@"Updates"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *names = [fm contentsOfDirectoryAtPath:dir error:NULL];
    if (names.count == 0) return;

    NSString *current = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"0";
    for (NSString *name in names) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"ipa"]) continue;
        NSString *path = [dir stringByAppendingPathComponent:name];
        NSString *marker = [path stringByAppendingString:@".version"];
        NSString *ver = [NSString stringWithContentsOfFile:marker
                                                 encoding:NSUTF8StringEncoding
                                                    error:NULL];
        ver = [ver stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (ver.length == 0) continue;   /* unknown/legacy download: leave it alone */
        if (!OPVersionIsNewer(ver, current)) {
            [fm removeItemAtPath:path error:NULL];
            [fm removeItemAtPath:marker error:NULL];
            OPDebugUI(@"已清理更新包 %@（%@ → 当前 %@）", name, ver, current);
        }
    }

    /* Drop markers whose IPA is already gone (for example after an interrupted cleanup). */
    for (NSString *name in names) {
        if (![name.pathExtension.lowercaseString isEqualToString:@"version"]) continue;
        NSString *marker = [dir stringByAppendingPathComponent:name];
        NSString *ipa = [marker stringByDeletingPathExtension];
        if (![fm fileExistsAtPath:ipa]) [fm removeItemAtPath:marker error:NULL];
    }
    if ([fm contentsOfDirectoryAtPath:dir error:NULL].count == 0) {
        [fm removeItemAtPath:dir error:NULL];
    }
}

static NSString *OPPlainReleaseNotes(NSString *markdown)
{
    if (!markdown.length) return @"";
    NSMutableString *s = [markdown mutableCopy];
    NSRegularExpression *img = [NSRegularExpression regularExpressionWithPattern:@"!\\[[^\\]]*\\]\\([^\\)]*\\)" options:0 error:nil];
    [img replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    NSRegularExpression *link = [NSRegularExpression regularExpressionWithPattern:@"\\[([^\\]]*)\\]\\([^\\)]*\\)" options:0 error:nil];
    [link replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@"$1"];
    NSRegularExpression *head = [NSRegularExpression regularExpressionWithPattern:@"(?m)^#{1,6}\\s*" options:0 error:nil];
    [head replaceMatchesInString:s options:0 range:NSMakeRange(0, s.length) withTemplate:@""];
    [s replaceOccurrencesOfString:@"**" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"__" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    [s replaceOccurrencesOfString:@"`" withString:@"" options:0 range:NSMakeRange(0, s.length)];
    return [s stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
}


/* ------------------------------------------------------------------ */
/* 更新面板：日志可滚动，三个按钮                                       */
/* ------------------------------------------------------------------ */

@interface OPUpdateSheet : UIViewController
@property (nonatomic, copy) NSString *versionText;
@property (nonatomic, copy) NSString *notes;
@property (nonatomic, copy) NSString *installHint;
@property (nonatomic, copy) void (^onUpdate)(void);
@property (nonatomic, copy) void (^onSkip)(void);
@end

@implementation OPUpdateSheet
{
    UIScrollView *_scroll;
    UITextView *_text;
    BOOL _closed;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = OPGroupedBG();

    UILabel *title = OPLabel(OPF(T(@"发现新版本 %@"), self.versionText),
                             OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());

    _text = [[UITextView alloc] init];
    _text.translatesAutoresizingMaskIntoConstraints = NO;
    _text.editable = NO;
    _text.selectable = YES;
    _text.backgroundColor = OPCardBG();
    _text.layer.cornerRadius = OPModernUIEnabled() ? 16.0 : 12.0;
    _text.clipsToBounds = YES;
    _text.textContainerInset = UIEdgeInsetsMake(14, 12, 14, 12);
    _text.textColor = OPLabelColor();
    _text.font = OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular);
    _text.adjustsFontForContentSizeCategory = YES;
    _text.text = self.notes.length ? self.notes : T(@"这个版本没有写更新日志。");

    UILabel *hint = OPLabel(self.installHint ?: @"", OPFont(UIFontTextStyleFootnote, UIFontWeightRegular),
                            OPSecondaryLabelColor());
    hint.numberOfLines = 0;
    hint.hidden = (self.installHint.length == 0);

    UIButton *update = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [update setTitle:T(@"更新") forState:UIControlStateNormal];
    [update setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    update.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(update);
    update.backgroundColor = OPAccentColor();
    update.layer.cornerRadius = 12.0;
    update.clipsToBounds = YES;
    [update addTarget:self action:@selector(updateTapped) forControlEvents:UIControlEventTouchUpInside];
    update.translatesAutoresizingMaskIntoConstraints = NO;
    update.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [update.heightAnchor constraintGreaterThanOrEqualToConstant:50.0].active = YES;
    OPApplyModernButtonStyle(update, YES, 50.0);

    UIButton *skip = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [skip setTitle:T(@"此版本不再提醒") forState:UIControlStateNormal];
    [skip setTitleColor:OPAccentColor() forState:UIControlStateNormal];
    skip.titleLabel.font = OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(skip);
    skip.layer.cornerRadius = 12.0;
    skip.layer.borderWidth = 1.0;
    skip.layer.borderColor = OPAccentColor().CGColor;
    [skip addTarget:self action:@selector(skipTapped) forControlEvents:UIControlEventTouchUpInside];
    skip.translatesAutoresizingMaskIntoConstraints = NO;
    skip.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [skip.heightAnchor constraintGreaterThanOrEqualToConstant:50.0].active = YES;
    OPApplyModernButtonStyle(skip, NO, 50.0);
    UIButton *later = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [later setTitle:T(@"忽略") forState:UIControlStateNormal];
    [later setTitleColor:OPAccentColor() forState:UIControlStateNormal];
    later.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightRegular);
    OPConfigureButtonTitle(later);
    [later addTarget:self action:@selector(laterTapped) forControlEvents:UIControlEventTouchUpInside];
    later.translatesAutoresizingMaskIntoConstraints = NO;
    [later.heightAnchor constraintGreaterThanOrEqualToConstant:44.0].active = YES;

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:@[title, _text, hint, update, skip, later]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [box setCustomSpacing:16.0 afterView:_text];
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [_text.heightAnchor constraintGreaterThanOrEqualToConstant:160],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    BOOL wide = self.view.bounds.size.width > 560.0;
    CGFloat sheetHeight = 580.0;
    if (@available(iOS 11.0, *)) {
        sheetHeight = [[UIFontMetrics metricsForTextStyle:UIFontTextStyleBody]
                       scaledValueForValue:sheetHeight];
        if (self.view.window) {
            CGFloat maxHeight = CGRectGetHeight(self.view.window.bounds) - 80.0;
            if (maxHeight > 300.0) sheetHeight = MIN(sheetHeight, maxHeight);
        }
    }
    self.preferredContentSize = CGSizeMake(wide ? 480 : self.view.bounds.size.width,
                                           wide ? sheetHeight : self.view.bounds.size.height);
}

- (void)updateTapped { [self finish:self.onUpdate]; }
- (void)skipTapped   { [self finish:self.onSkip]; }
- (void)laterTapped  { [self finish:nil]; }

- (void)finish:(void (^)(void))then
{
    if (_closed) return;
    _closed = YES;
    [self dismissViewControllerAnimated:YES completion:^{ if (then) then(); }];
}
@end

/* ------------------------------------------------------------------ */
/* 检测结果面板：比系统 Alert 更适合展示长特征和操作按钮                 */
/* ------------------------------------------------------------------ */

@interface OPDetectSheet : UIViewController
@property (nonatomic, copy) NSDictionary *result;
@property (nonatomic, assign) BOOL patched;
@property (nonatomic, copy) void (^onProcess)(void);
@property (nonatomic, assign) BOOL customLayout;
@property (nonatomic, copy) NSArray<NSDictionary<NSString *, id> *> *customSections;
@property (nonatomic, copy) NSString *customStatus;
@property (nonatomic, copy) NSString *customStatusDetail;
@property (nonatomic, assign) BOOL canProcess;
@end

@implementation OPDetectSheet
{
    BOOL _closed;
}

- (UIView *)sectionTitle:(NSString *)text
{
    return OPLabel(text, OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold), OPSecondaryLabelColor());
}

- (UIView *)bullet:(NSString *)text
{
    return OPLabel(text, OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor());
}

- (UIButton *)buttonWithTitle:(NSString *)title primary:(BOOL)primary action:(SEL)action
{
    UIButton *b = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [b setTitle:title forState:UIControlStateNormal];
    if (primary) {
        [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
        b.backgroundColor = OPAccentColor();
        b.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    } else {
        [b setTitleColor:OPAccentColor() forState:UIControlStateNormal];
        b.backgroundColor = [UIColor clearColor];
        b.layer.borderWidth = 1.0;
        b.layer.borderColor = OPAccentColor().CGColor;
        b.titleLabel.font = OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold);
    }
    OPConfigureButtonTitle(b);
    b.layer.cornerRadius = 12.0;
    b.clipsToBounds = YES;
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    b.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:48.0].active = YES;
    OPApplyModernButtonStyle(b, primary, 48.0);
    return b;
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    BOOL classic = !OPModernUIEnabled();
    self.view.backgroundColor = classic ? OPGroupedBG() : OPCardBG();

    NSString *version = self.result[@"version"] ?: @"?";
    NSString *build = self.result[@"build"] ?: @"?";
    NSString *bundleId = self.result[@"bundleId"] ?: @"?";
    NSString *method = self.result[@"method"] ?: @"?";
    NSString *why = self.result[@"why"] ?: @"?";
    unsigned long long offset = [self.result[@"offset"] unsignedLongLongValue];
    int score = [self.result[@"score"] intValue];

    UILabel *title = OPLabel(T(@"检测结果"), OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    UILabel *sub = OPLabel([NSString stringWithFormat:@"%@ %@ (%@)", T(@"版本"), version, build],
                           OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());

    BOOL custom = self.customLayout;
    NSString *statusText = custom
        ? (self.customStatus.length ? self.customStatus : T(@"无法处理"))
        : (self.patched ? T(@"已经处理过") : T(@"可以处理"));
    BOOL statusReady = custom ? self.canProcess : !self.patched;
    UILabel *status = OPLabel(statusText,
                              OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                              statusReady ? OPLabelColor() : OPSecondaryLabelColor());
    NSMutableArray<UIView *> *items = [NSMutableArray arrayWithObject:status];
    UILabel *message = nil;
    NSString *detail = custom
        ? self.customStatusDetail
        : (self.patched ? T(@"这个 IPA 已经去过 OreUI 了，无需重复处理") : nil);
    if (detail.length) {
        message = OPLabel(detail,
                          OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor());
        [items addObject:message];
    }

    UIView *lastInfo = nil;
    if (custom) {
        for (NSDictionary<NSString *, id> *section in self.customSections) {
            NSString *sectionTitle = [section[@"title"] isKindOfClass:[NSString class]]
                ? section[@"title"] : nil;
            NSArray *lines = [section[@"lines"] isKindOfClass:[NSArray class]]
                ? section[@"lines"] : @[];
            if (sectionTitle.length) [items addObject:[self sectionTitle:sectionTitle]];
            for (NSString *line in lines) {
                [items addObject:[self bullet:[NSString stringWithFormat:@"• %@", line]]];
            }
        }
        lastInfo = items.lastObject;
    } else {
        [items addObject:[self sectionTitle:T(@"检测信息")]];
        [items addObject:[self bullet:[NSString stringWithFormat:@"• %@", OPF(@"应用：%@", bundleId)]]];
        [items addObject:[self bullet:[NSString stringWithFormat:@"• %@", OPF(@"定位方式：%s", method.UTF8String)]]];
        lastInfo = [self bullet:[NSString stringWithFormat:@"• %@",
                                        OPF(@"函数偏移：0x%08llX  score=%d", offset, score)]];
        [items addObject:lastInfo];
        [items addObject:[self sectionTitle:T(@"特征")]];
        [items addObject:[self bullet:[NSString stringWithFormat:@"• %@", why]]];
    }

    UIStackView *content = [[UIStackView alloc] initWithArrangedSubviews:items];
    content.axis = UILayoutConstraintAxisVertical;
    content.spacing = 10.0;
    [content setCustomSpacing:6.0 afterView:(message ?: status)];
    [content setCustomSpacing:16.0 afterView:lastInfo];
    content.translatesAutoresizingMaskIntoConstraints = NO;

    UIScrollView *scroll = [[UIScrollView alloc] init];
    scroll.translatesAutoresizingMaskIntoConstraints = NO;
    scroll.alwaysBounceVertical = YES;
    if (classic) {
        content.layoutMargins = UIEdgeInsetsMake(16, 16, 16, 16);
        content.layoutMarginsRelativeArrangement = YES;
    }
    [scroll addSubview:content];
    [NSLayoutConstraint activateConstraints:@[
        [content.topAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.topAnchor],
        [content.bottomAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.bottomAnchor],
        [content.leadingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.leadingAnchor],
        [content.trailingAnchor constraintEqualToAnchor:scroll.contentLayoutGuide.trailingAnchor],
        [content.widthAnchor constraintEqualToAnchor:scroll.frameLayoutGuide.widthAnchor],
    ]];

    NSMutableArray<UIView *> *boxItems = [NSMutableArray arrayWithObjects:title, sub, scroll, nil];
    BOOL showProcess = custom ? self.canProcess : !self.patched;
    if (showProcess) {
        [boxItems addObject:[self buttonWithTitle:T(@"开始处理")
                                         primary:YES
                                          action:@selector(processTapped)]];
    }
    [boxItems addObject:[self buttonWithTitle:T(@"关闭")
                                     primary:(custom ? !self.canProcess : self.patched)
                                      action:@selector(closeTapped)]];
    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:boxItems];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [box setCustomSpacing:2.0 afterView:title];
    [box setCustomSpacing:14.0 afterView:sub];
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:20],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-16],
        [scroll.heightAnchor constraintGreaterThanOrEqualToConstant:120],
    ]];
}

- (void)processTapped
{
    if (_closed) return;
    _closed = YES;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onProcess) self.onProcess();
    }];
}

- (void)closeTapped
{
    if (_closed) return;
    _closed = YES;
    [self dismissViewControllerAnimated:YES completion:nil];
}
@end

/* ------------------------------------------------------------------ */
/* 更新包下载面板（应用内下载，带进度和取消）                           */
/* ------------------------------------------------------------------ */

@interface OPDownloadSheet : UIViewController <NSURLSessionDownloadDelegate>
@property (nonatomic, copy) NSString *urlString;
@property (nonatomic, copy) NSString *fileName;
@property (nonatomic, copy) NSString *destinationPath;
@property (nonatomic, copy) void (^onFinished)(NSString *path, NSError *error);
@property (nonatomic, copy) void (^onCancel)(void);
@end

@implementation OPDownloadSheet
{
    UIProgressView *_progress;
    UILabel *_status;
    UIButton *_cancelButton;
    NSURLSession *_session;
    NSURLSessionDownloadTask *_task;
    NSString *_savedPath;
    NSError *_saveError;
    BOOL _started;
    BOOL _finished;
}

- (void)dealloc
{
    [_task cancel];
    [_session invalidateAndCancel];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.view.backgroundColor = OPGroupedBG();

    UILabel *title = OPLabel(T(@"正在下载更新"),
                             OPFont(UIFontTextStyleTitle2, UIFontWeightBold), OPLabelColor());
    UILabel *file = OPLabel(self.fileName ?: @"",
                            OPFont(UIFontTextStyleFootnote, UIFontWeightRegular), OPSecondaryLabelColor());
    file.lineBreakMode = NSLineBreakByTruncatingMiddle;

    _progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    _progress.translatesAutoresizingMaskIntoConstraints = NO;
    _progress.progress = 0.0;
    _progress.progressTintColor = OPAccentColor();
    _progress.trackTintColor = [UIColor colorWithWhite:0.90f alpha:1.0f];
    _progress.layer.cornerRadius = 3.0;
    _progress.clipsToBounds = YES;
    _progress.isAccessibilityElement = YES;
    _progress.accessibilityLabel = T(@"下载进度");
    _progress.accessibilityValue = @"0%";
    [_progress.heightAnchor constraintEqualToConstant:6.0].active = YES;

    _status = OPLabel(T(@"正在下载更新…"),
                      OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());
    _status.numberOfLines = 0;

    _cancelButton = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    [_cancelButton setTitle:T(@"取消") forState:UIControlStateNormal];
    [_cancelButton setTitleColor:OPAccentColor() forState:UIControlStateNormal];
    _cancelButton.titleLabel.font = OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(_cancelButton);
    _cancelButton.layer.cornerRadius = 12.0;
    _cancelButton.layer.borderWidth = 1.0;
    _cancelButton.layer.borderColor = OPAccentColor().CGColor;
    [_cancelButton addTarget:self action:@selector(cancelTapped) forControlEvents:UIControlEventTouchUpInside];
    _cancelButton.translatesAutoresizingMaskIntoConstraints = NO;
    _cancelButton.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [_cancelButton.heightAnchor constraintGreaterThanOrEqualToConstant:50.0].active = YES;
    OPApplyModernButtonStyle(_cancelButton, NO, 50.0);

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[title, file, _progress, _status, _cancelButton]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 12.0;
    box.translatesAutoresizingMaskIntoConstraints = NO;
    [box setCustomSpacing:10.0 afterView:file];
    [box setCustomSpacing:16.0 afterView:_status];
    [self.view addSubview:box];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    [NSLayoutConstraint activateConstraints:@[
        [box.topAnchor constraintEqualToAnchor:safe.topAnchor constant:24],
        [box.leadingAnchor constraintEqualToAnchor:safe.leadingAnchor constant:20],
        [box.trailingAnchor constraintEqualToAnchor:safe.trailingAnchor constant:-20],
        [box.bottomAnchor constraintLessThanOrEqualToAnchor:safe.bottomAnchor constant:-16],
    ]];
}

- (void)viewWillLayoutSubviews
{
    [super viewWillLayoutSubviews];
    BOOL wide = self.view.bounds.size.width > 560.0;
    self.preferredContentSize = CGSizeMake(wide ? 420.0 : self.view.bounds.size.width,
                                           wide ? 300.0 : self.view.bounds.size.height);
}

- (void)viewDidAppear:(BOOL)animated
{
    [super viewDidAppear:animated];
    if (_started) return;
    _started = YES;
    [self startDownload];
}

- (void)startDownload
{
    NSURL *url = [NSURL URLWithString:self.urlString ?: @""];
    if (!url || !OPIsTrustedUpdateURL(self.urlString ?: @"")) {
        NSError *e = [NSError errorWithDomain:@"OreUIUpdate" code:1
                                     userInfo:@{NSLocalizedDescriptionKey: T(@"下载地址无效")}];
        [self finishWithPath:nil error:e];
        return;
    }
    NSURLSessionConfiguration *cfg = [NSURLSessionConfiguration defaultSessionConfiguration];
    cfg.timeoutIntervalForRequest = 30.0;
    cfg.timeoutIntervalForResource = 180.0;
    cfg.requestCachePolicy = NSURLRequestReloadIgnoringLocalCacheData;
    cfg.URLCache = nil;
    _session = [NSURLSession sessionWithConfiguration:cfg delegate:self delegateQueue:[NSOperationQueue mainQueue]];
    _task = [_session downloadTaskWithURL:url];
    [_task resume];
}

- (void)URLSession:(NSURLSession *)session
              task:(NSURLSessionTask *)task
willPerformHTTPRedirection:(NSHTTPURLResponse *)response
        newRequest:(NSURLRequest *)request
 completionHandler:(void (^)(NSURLRequest * _Nullable))completionHandler
{
    if (OPIsTrustedUpdateURL(request.URL.absoluteString)) {
        completionHandler(request);
        return;
    }
    if (!_saveError) {
        _saveError = [NSError errorWithDomain:@"OreUIUpdate" code:5
                                     userInfo:@{NSLocalizedDescriptionKey: T(@"下载地址无效")}];
    }
    completionHandler(nil);
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
      didWriteData:(int64_t)bytesWritten
 totalBytesWritten:(int64_t)totalBytesWritten
totalBytesExpectedToWrite:(int64_t)totalBytesExpectedToWrite
{
    if (_finished) return;
    if (totalBytesExpectedToWrite <= 0) return;
    double p = (double)totalBytesWritten / (double)totalBytesExpectedToWrite;
    if (p < 0.0) p = 0.0;
    if (p > 1.0) p = 1.0;
    [_progress setProgress:(float)p animated:YES];
    int pct = (int)(p * 100.0);
    _status.text = OPF(@"下载中… %d%%", pct);
    _progress.accessibilityValue = [NSString stringWithFormat:@"%d%%", pct];
}

- (void)URLSession:(NSURLSession *)session
      downloadTask:(NSURLSessionDownloadTask *)downloadTask
didFinishDownloadingToURL:(NSURL *)location
{
    if (_finished) return;
    NSString *dest = self.destinationPath;
    if (dest.length == 0) {
        _saveError = [NSError errorWithDomain:@"OreUIUpdate" code:2
                                    userInfo:@{NSLocalizedDescriptionKey: T(@"无法保存更新包")}];
        return;
    }
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *dir = [dest stringByDeletingLastPathComponent];
    [fm createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm removeItemAtPath:dest error:NULL];
    [fm removeItemAtPath:[dest stringByAppendingString:@".version"] error:NULL];
    NSError *moveError = nil;
    if ([fm moveItemAtURL:location toURL:[NSURL fileURLWithPath:dest] error:&moveError]) {
        _savedPath = dest;
    } else {
        _saveError = moveError ?: [NSError errorWithDomain:@"OreUIUpdate" code:3
                                                 userInfo:@{NSLocalizedDescriptionKey: T(@"无法保存更新包")}];
    }
}

- (void)URLSession:(NSURLSession *)session task:(NSURLSessionTask *)task didCompleteWithError:(NSError *)error
{
    if (_finished) return;
    NSError *finalError = error ?: _saveError;
    NSString *path = _savedPath;
    if (!finalError && path.length == 0) {
        finalError = [NSError errorWithDomain:@"OreUIUpdate" code:4
                                    userInfo:@{NSLocalizedDescriptionKey: T(@"下载失败")}];
    }
    [self finishWithPath:path error:finalError];
}

- (void)finishWithPath:(NSString *)path error:(NSError *)error
{
    if (_finished) return;
    _finished = YES;
    [_session finishTasksAndInvalidate];
    _session = nil;
    _task = nil;
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onFinished) self.onFinished(path, error);
    }];
}

- (void)cancelTapped
{
    if (_finished) return;
    _finished = YES;
    [_task cancel];
    [_session invalidateAndCancel];
    _task = nil;
    _session = nil;
    if (_savedPath.length > 0) {
        NSFileManager *fm = [NSFileManager defaultManager];
        [fm removeItemAtPath:_savedPath error:NULL];
        [fm removeItemAtPath:[_savedPath stringByAppendingString:@".version"] error:NULL];
    }
    [self dismissViewControllerAnimated:YES completion:^{
        if (self.onCancel) self.onCancel();
    }];
}
@end

@implementation OPViewController

- (void)dealloc
{
    [_progressTimer invalidate];
}

- (void)presentViewController:(UIViewController *)viewControllerToPresent
                     animated:(BOOL)flag
    completion:(void (^)(void))completion
{
    if (@available(iOS 15.0, *)) {
        if (OPModernUIEnabled()) {
            BOOL phone = (self.traitCollection.userInterfaceIdiom == UIUserInterfaceIdiomPhone);
            if (phone || getenv("OP_PHONE_SHEET_PREVIEW")) {
                BOOL appSheet = [viewControllerToPresent isKindOfClass:[OPAboutSheet class]] ||
                                [viewControllerToPresent isKindOfClass:[OPShareImportSheet class]] ||
                                [viewControllerToPresent isKindOfClass:[OPChoiceSheet class]] ||
                                [viewControllerToPresent isKindOfClass:[OPUpdateSheet class]] ||
                                [viewControllerToPresent isKindOfClass:[OPDetectSheet class]] ||
                                [viewControllerToPresent isKindOfClass:[OPDownloadSheet class]];
                if (appSheet) {
                    viewControllerToPresent.modalPresentationStyle = UIModalPresentationPageSheet;
                    UISheetPresentationController *sheet = viewControllerToPresent.sheetPresentationController;
                    if (sheet) {
                        BOOL startMedium = [viewControllerToPresent isKindOfClass:[OPShareImportSheet class]] ||
                                           [viewControllerToPresent isKindOfClass:[OPDownloadSheet class]];
                        BOOL allowMedium = startMedium ||
                                           [viewControllerToPresent isKindOfClass:[OPChoiceSheet class]];
                        sheet.detents = allowMedium
                            ? @[[UISheetPresentationControllerDetent mediumDetent],
                                [UISheetPresentationControllerDetent largeDetent]]
                            : @[[UISheetPresentationControllerDetent largeDetent]];
                        sheet.selectedDetentIdentifier = startMedium
                            ? UISheetPresentationControllerDetentIdentifierMedium
                            : UISheetPresentationControllerDetentIdentifierLarge;
                        sheet.prefersGrabberVisible = !viewControllerToPresent.modalInPresentation;
                        sheet.preferredCornerRadius = 20.0;
                    }
                }
            }
        }
    }
    viewControllerToPresent.view.accessibilityViewIsModal = YES;
    [super presentViewController:viewControllerToPresent animated:flag completion:^{
        if (completion) completion();
        if (UIAccessibilityIsVoiceOverRunning()) {
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification,
                                            viewControllerToPresent.view);
        }
    }];
}

- (void)viewDidLoad
{
    [super viewDidLoad];
    self.title = T(@"去OreUI打包");
    self.view.backgroundColor = OPGroupedBG();
    self.logText = [NSMutableString string];
    self.customBundleID = [[NSUserDefaults standardUserDefaults] stringForKey:@"OPBundleID"];
    NSString *savedPack = [[NSUserDefaults standardUserDefaults] stringForKey:@"OPShaderPackPath"];
    BOOL savedPackExists = savedPack.length &&
        [[NSFileManager defaultManager] fileExistsAtPath:savedPack];
    if (savedPackExists) {
        self.shaderPackPath = savedPack;
        NSString *savedSource = [[NSUserDefaults standardUserDefaults] stringForKey:@"OPShaderPackSourcePath"];
        if (savedSource.length && [[NSFileManager defaultManager] fileExistsAtPath:savedSource]) {
            self.shaderPackSourcePath = savedSource;
        }
    } else if (savedPack.length) {
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"OPShaderPackPath"];
        [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"OPShaderPackSourcePath"];
    }
    self.rows = [NSMutableArray array];
    self.selection = [NSMutableSet set];

    if (@available(iOS 11.0, *)) self.navigationItem.largeTitleDisplayMode = UINavigationItemLargeTitleDisplayModeAlways;
    UIBarButtonItem *refresh =
        [[UIBarButtonItem alloc] initWithBarButtonSystemItem:UIBarButtonSystemItemRefresh
                                                       target:self
                                                       action:@selector(rescan)];
    self.refreshItem = refresh;
    self.selectItem = [[UIBarButtonItem alloc] initWithTitle:T(@"选择")
                                                       style:UIBarButtonItemStylePlain
                                                      target:self
                                                      action:@selector(toggleSelecting)];
    self.selectDoneItem = [[UIBarButtonItem alloc] initWithTitle:T(@"取消")
                                                           style:UIBarButtonItemStylePlain
                                                          target:self
                                                          action:@selector(toggleSelecting)];
    self.cancelItem = [[UIBarButtonItem alloc] initWithTitle:T(@"取消")
                                                      style:UIBarButtonItemStylePlain
                                                     target:self
                                                     action:@selector(cancelTapped)];
    if (OPModernUIEnabled()) {
        self.selectItem.accessibilityLabel = T(@"多选");
        self.selectItem.accessibilityHint = T(@"进入多选管理，不改变当前处理目标");
        self.selectDoneItem.accessibilityLabel = T(@"退出多选");
        self.selectDoneItem.accessibilityHint = T(@"返回单选处理目标");
    }
    [self updateRightBarItems];
    UIImage *globe = [OPIconImage(@"globe", 22.0, OPAccentColor())
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    self.languageItem = [[UIBarButtonItem alloc] initWithImage:globe
                                                         style:UIBarButtonItemStylePlain
                                                        target:self
                                                        action:@selector(languageTapped)];
    self.languageItem.accessibilityLabel = T(@"语言");
    self.navigationItem.leftBarButtonItems = @[self.languageItem];

    self.scroll = [[UIScrollView alloc] init];
    self.scroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.scroll.alwaysBounceVertical = YES;
    if (@available(iOS 11.0, *)) self.scroll.contentInsetAdjustmentBehavior = UIScrollViewContentInsetAdjustmentAutomatic;
    [self.view addSubview:self.scroll];

    self.stack = [[UIStackView alloc] init];
    self.stack.axis = UILayoutConstraintAxisVertical;
    self.stack.spacing = OPModernUIEnabled() ? 24.0 : 16.0;
    self.stack.translatesAutoresizingMaskIntoConstraints = NO;
    [self.scroll addSubview:self.stack];

    self.maxWidthConstraint = [self.stack.widthAnchor constraintLessThanOrEqualToConstant:680.0];
    UILayoutGuide *content = self.scroll.contentLayoutGuide;
    self.contentWidthConstraint =
        [self.stack.widthAnchor constraintEqualToAnchor:content.widthAnchor constant:-32.0];
    self.contentWidthConstraint.priority = 999;
    CGFloat topPad = 16.0;
    CGFloat bottomPad = 24.0;
    if (OPModernUIEnabled()) {
        topPad = 24.0;
        bottomPad = 32.0;
    }
    [NSLayoutConstraint activateConstraints:@[
        [self.scroll.topAnchor constraintEqualToAnchor:self.view.topAnchor],
        [self.scroll.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
        [self.scroll.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
        [self.scroll.bottomAnchor constraintEqualToAnchor:self.view.bottomAnchor],

        [content.widthAnchor constraintEqualToAnchor:self.scroll.frameLayoutGuide.widthAnchor],
        [self.stack.centerXAnchor constraintEqualToAnchor:content.centerXAnchor],
        self.contentWidthConstraint,
        self.maxWidthConstraint,
        [self.stack.topAnchor constraintEqualToAnchor:content.topAnchor constant:topPad],
        [self.stack.bottomAnchor constraintEqualToAnchor:content.bottomAnchor constant:-bottomPad],
    ]];

    self.headerBox = [self buildHeader];
    self.importCard = [self buildImportCard];
    self.actionCard = [self buildActionCard];

    if (OPSupportsNewUIStyle()) self.settingsCard = [self buildSettingsCard];
    self.debugCard = [self buildDebugCard];
    self.creditsCard = [self buildCreditsCard];
    self.resourceCard = [self buildResourceCard];
    [self buildWorkflowBar];
    [self buildBatchBar];
    [self layoutSections];

    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(importedFile:)
                                                 name:@"OPImportedFile"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handlePickFileNotification:)
                                                 name:@"OPPickFile"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(handleShareDebugNotification:)
                                                 name:@"OPShareDebugLog"
                                               object:nil];
    [[NSNotificationCenter defaultCenter] addObserver:self
                                             selector:@selector(accessibilityDisplayChanged)
                                                 name:UIAccessibilityDarkerSystemColorsStatusDidChangeNotification
                                               object:nil];
    if (@available(iOS 14.0, *)) {
        [[NSNotificationCenter defaultCenter] addObserver:self
                                                 selector:@selector(accessibilityDisplayChanged)
                                                     name:UIAccessibilityButtonShapesEnabledStatusDidChangeNotification
                                                   object:nil];
    }
    [self updateRightBarItems];
    [self rescan];
    OPCleanupInstalledUpdates();
    if (!self.suppressUpdateCheck) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.5 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{ [self checkForUpdates]; });
    }
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"OPDebugEnabled"]) {
        gOPDebugOn = YES;
        OPDebugSys(@"App 启动 · 可见文件 %lu 个 · 进程 %.0f MB", (unsigned long)self.files.count, OPResidentMB());
    }
}

- (void)accessibilityDisplayChanged
{
    [self rebuildInterfacePreservingSelection];
}

- (void)viewDidLayoutSubviews
{
    [super viewDidLayoutSubviews];
    [self updateScrollInsets];
    if (self.fileScroll && self.fileList) {
        BOOL canScroll = self.fileList.bounds.size.height > self.fileScroll.bounds.size.height + 0.5;
        if (self.fileScroll.scrollEnabled != canScroll) {
            self.fileScroll.scrollEnabled = canScroll;
        }
    }
}

/* 折叠屏 / iPad 分屏：宽度类变化时重排（展开=regular 两列，折叠=compact 单列） */
- (void)traitCollectionDidChange:(UITraitCollection *)previousTraitCollection
{
    [super traitCollectionDidChange:previousTraitCollection];
    if (@available(iOS 10.0, *)) {
        BOOL sizeClassChanged = previousTraitCollection &&
            previousTraitCollection.horizontalSizeClass != self.traitCollection.horizontalSizeClass;
        BOOL textSizeChanged = previousTraitCollection &&
            ![previousTraitCollection.preferredContentSizeCategory
              isEqualToString:self.traitCollection.preferredContentSizeCategory];
        if (sizeClassChanged || textSizeChanged) {
            if (textSizeChanged) {
                [self updateModeStyleForContentSize];
                [self updateBatchBarLayoutForContentSize];
                [self updateWorkflowBarLayoutForContentSize];
            }
            [self layoutSections];
        }
    }
}

- (void)viewWillTransitionToSize:(CGSize)size
       withTransitionCoordinator:(id<UIViewControllerTransitionCoordinator>)coordinator
{
    [super viewWillTransitionToSize:size withTransitionCoordinator:coordinator];
    [coordinator animateAlongsideTransition:^(id<UIViewControllerTransitionCoordinatorContext> ctx) {
        [self layoutSections];
        [self updateScrollInsets];
    } completion:nil];
}

- (void)layoutSections
{
    if (!self.stack) return;
    [self updateModeStyleForContentSize];
    CGFloat oldOffsetY = self.scroll.contentOffset.y;
    BOOL accessibilityText = OPLargeTextLayout(self.traitCollection.preferredContentSizeCategory);
    BOOL modern = OPModernUIEnabled();
    /* 超大字号时优先保证可读性：即使 iPad / 展开的折叠屏也改用单列 */
    BOOL wide = !accessibilityText &&
                ((self.traitCollection.horizontalSizeClass == UIUserInterfaceSizeClassRegular) ||
                 CGRectGetWidth(self.view.bounds) >= 700.0);

    for (UIView *v in [self.stack.arrangedSubviews copy]) {
        [self.stack removeArrangedSubview:v];
        [v removeFromSuperview];
    }

    if (self.headerBox) [self.stack addArrangedSubview:self.headerBox];

    /*
       新 UI：主操作列 + 辅助列，资源卡全宽放底部。
       经典样式：主操作列 + 辅助列，资源卡归入辅助列，避免右侧过短、
       资源横跨全宽造成旧版页面重心失衡。
    */
    NSArray<UIView *> *left = @[self.importCard, self.actionCard];
    NSMutableArray<UIView *> *right = [NSMutableArray array];
    NSMutableArray<UIView *> *cards = [NSMutableArray arrayWithArray:left];
    if (self.settingsCard) {
        [right addObject:self.settingsCard];
        [cards addObject:self.settingsCard];
    }
    [right addObjectsFromArray:@[self.debugCard, self.creditsCard]];
    [cards addObjectsFromArray:@[self.debugCard, self.creditsCard]];
    if (!modern) {
        /* 旧版把资源纳入辅助列，让左右两列职责与高度更均衡。 */
        [right addObject:self.resourceCard];
    }
    [cards addObject:self.resourceCard];
    CGFloat gap = modern ? 24.0 : 16.0;

    if (wide) {
        UIView *l = OPColumnWithCards(left, gap);
        UIView *r = OPColumnWithCards(right, gap);
        UIStackView *cols = [[UIStackView alloc] initWithArrangedSubviews:@[l, r]];
        cols.axis = UILayoutConstraintAxisHorizontal;
        cols.spacing = gap;
        cols.distribution = UIStackViewDistributionFillEqually;
        cols.alignment = UIStackViewAlignmentTop;
        [self.stack addArrangedSubview:cols];
        if (modern && self.resourceCard) [self.stack addArrangedSubview:self.resourceCard];
    } else {
        for (UIView *v in cards) [self.stack addArrangedSubview:v];
    }

    [self renumberSections:cards];
    self.maxWidthConstraint.constant = wide ? 1040.0 : (modern ? 680.0 : 660.0);
    self.contentWidthConstraint.constant = wide ? -48.0 : -32.0;
    self.fileListMaxHeightConstraint.constant = wide ? 360.0 : 300.0;

    for (UIView *v in self.stack.arrangedSubviews) {
        v.translatesAutoresizingMaskIntoConstraints = NO;
    }
    [self.stack layoutIfNeeded];
    CGFloat maxY = MAX(0.0, self.scroll.contentSize.height - self.scroll.bounds.size.height
                              + self.scroll.adjustedContentInset.bottom);
    if (oldOffsetY > 0.0) {
        self.scroll.contentOffset = CGPointMake(0.0, MIN(oldOffsetY, maxY));
    }
}

- (void)renumberSectionLabel:(UILabel *)label index:(NSInteger)n
{
    if (!label) return;
    if (label.tag == 1001) return;   /* iOS 13+ 用图标标题，不再加数字 */
    NSString *text = label.text ?: @"";
    NSRange sep = [text rangeOfString:@" · "];
    NSString *base = sep.location == NSNotFound ? text : [text substringFromIndex:NSMaxRange(sep)];
    label.text = OPF(@"%ld · %@", (long)n, base);
}

- (void)renumberSections:(NSArray<UIView *> *)cards
{
    NSInteger n = 1;
    for (UIView *card in cards) {
        UILabel *label = nil;
        if (card == self.importCard) label = self.importHeadLabel;
        else if (card == self.actionCard) label = self.actionHeadLabel;
        else if (card == self.settingsCard) label = self.settingsHeadLabel;
        else if (card == self.debugCard) label = self.debugHeadLabel;
        else if (card == self.creditsCard) label = self.creditsHeadLabel;
        else if (card == self.resourceCard) label = self.resourceHeadLabel;
        [self renumberSectionLabel:label index:n++];
    }
}

- (void)updateScrollInsets
{
    if (!self.scroll) return;
    CGFloat bottom = 0;
    if (@available(iOS 11.0, *)) bottom = self.view.safeAreaInsets.bottom;
    if (self.batchBar && !self.batchBar.hidden) {
        [self.batchBar layoutIfNeeded];
        bottom += CGRectGetHeight(self.batchBar.bounds);
        if (OPModernUIEnabled()) bottom += 8.0;
    }
    if (self.workflowBar && !self.workflowBar.hidden) {
        [self.workflowBar layoutIfNeeded];
        bottom += CGRectGetHeight(self.workflowBar.bounds);
        if (OPModernUIEnabled()) bottom += 8.0;
    }
    UIEdgeInsets inset = UIEdgeInsetsMake(0, 0, bottom, 0);
    if (!UIEdgeInsetsEqualToEdgeInsets(self.scroll.contentInset, inset)) {
        self.scroll.contentInset = inset;
    }
    self.scroll.scrollIndicatorInsets = inset;
}

/* ---- sections ---- */

- (UIView *)buildHeader
{
    BOOL modern = OPModernUIEnabled();
    NSString *versionString = OPF(@"版本 %@", OPAppVersionDisplayString());

    UIView *badge = [[UIView alloc] init];
    badge.translatesAutoresizingMaskIntoConstraints = NO;
    badge.backgroundColor = [OPAccentColor() colorWithAlphaComponent:0.12];
    badge.layer.cornerRadius = 12.0;
    if (@available(iOS 13.0, *)) badge.layer.cornerCurve = @"continuous";

    UILabel *version = OPLabel(versionString,
                               OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                               OPLabelColor());
    version.textAlignment = NSTextAlignmentCenter;
    [badge addSubview:version];
    [NSLayoutConstraint activateConstraints:@[
        [version.leadingAnchor constraintEqualToAnchor:badge.leadingAnchor constant:10],
        [version.trailingAnchor constraintEqualToAnchor:badge.trailingAnchor constant:-10],
        [version.topAnchor constraintEqualToAnchor:badge.topAnchor constant:4],
        [version.bottomAnchor constraintEqualToAnchor:badge.bottomAnchor constant:-4],
    ]];

    UIView *badgeRow = [[UIView alloc] init];
    badgeRow.translatesAutoresizingMaskIntoConstraints = NO;
    [badgeRow addSubview:badge];
    [NSLayoutConstraint activateConstraints:@[
        [badge.leadingAnchor constraintEqualToAnchor:badgeRow.leadingAnchor],
        [badge.topAnchor constraintEqualToAnchor:badgeRow.topAnchor],
        [badge.bottomAnchor constraintEqualToAnchor:badgeRow.bottomAnchor],
        [badge.trailingAnchor constraintLessThanOrEqualToAnchor:badgeRow.trailingAnchor],
    ]];
    badgeRow.hidden = !modern;

    UILabel *sub = OPLabel(@"把你自己砸壳的 Minecraft IPA 处理成旧版 JSON UI 的版本。处理在本机完成，只有检查更新/下载更新时会联网。",
                           OPFont(UIFontTextStyleCallout, UIFontWeightRegular),
                           OPSecondaryLabelColor());

    /* 经典样式保持原有紧凑标题区，并显示与新版一致的版本标记。 */
    UILabel *classicVersion = OPLabel(versionString,
                                      OPFont(UIFontTextStyleSubheadline, UIFontWeightMedium),
                                      OPSecondaryLabelColor());
    classicVersion.hidden = modern;

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:@[badgeRow, sub, classicVersion]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 8.0;
    return box;
}

- (UIView *)buildImportCard
{
    UILabel *head = OPHeader(@"square.and.arrow.down", @"1 · 导入 IPA");
    self.importHeadLabel = head;

    self.dropZone = [[OPDropZone alloc] initWithFrame:CGRectZero];
    [self.dropZone addTarget:self action:@selector(pickTapped)
            forControlEvents:UIControlEventTouchUpInside];

    self.fileList = [[UIStackView alloc] init];
    self.fileList.axis = UILayoutConstraintAxisVertical;
    self.fileList.spacing = 0.0;

    self.emptyLabel = OPLabel(@"还没有 IPA，点上面的区域选一个吧。",
                              OPFont(UIFontTextStyleFootnote, UIFontWeightRegular),
                              OPSecondaryLabelColor());
    [self.fileList addArrangedSubview:self.emptyLabel];
    self.fileList.translatesAutoresizingMaskIntoConstraints = NO;

    self.fileScroll = [[UIScrollView alloc] init];
    self.fileScroll.translatesAutoresizingMaskIntoConstraints = NO;
    self.fileScroll.alwaysBounceVertical = NO;
    self.fileScroll.bounces = NO;
    self.fileScroll.scrollEnabled = NO;
    self.fileScroll.scrollsToTop = NO;
    self.fileScroll.directionalLockEnabled = YES;
    self.fileScroll.showsVerticalScrollIndicator = YES;
    self.fileScroll.backgroundColor = [UIColor clearColor];
    [self.fileScroll addSubview:self.fileList];
    [NSLayoutConstraint activateConstraints:@[
        [self.fileList.topAnchor constraintEqualToAnchor:self.fileScroll.contentLayoutGuide.topAnchor],
        [self.fileList.leadingAnchor constraintEqualToAnchor:self.fileScroll.contentLayoutGuide.leadingAnchor],
        [self.fileList.trailingAnchor constraintEqualToAnchor:self.fileScroll.contentLayoutGuide.trailingAnchor],
        [self.fileList.bottomAnchor constraintEqualToAnchor:self.fileScroll.contentLayoutGuide.bottomAnchor],
        [self.fileList.widthAnchor constraintEqualToAnchor:self.fileScroll.frameLayoutGuide.widthAnchor],
    ]];
    self.fileListMaxHeightConstraint =
        [self.fileScroll.heightAnchor constraintLessThanOrEqualToConstant:320.0];
    self.fileListMaxHeightConstraint.active = YES;
    NSLayoutConstraint *fit = [self.fileScroll.heightAnchor constraintEqualToAnchor:self.fileList.heightAnchor];
    fit.priority = 750.0;
    fit.active = YES;

    UIButton *info = [UIButton buttonWithType:UIButtonTypeSystem];
    UIImage *infoImage = [OPIconImage(@"info.circle", 22.0, OPAccentColor())
        imageWithRenderingMode:UIImageRenderingModeAlwaysTemplate];
    [info setImage:infoImage forState:UIControlStateNormal];
    info.tintColor = OPAccentColor();
    [info addTarget:self action:@selector(showShareImportHelp) forControlEvents:UIControlEventTouchUpInside];
    [info setContentHuggingPriority:UILayoutPriorityRequired forAxis:UILayoutConstraintAxisHorizontal];
    info.contentEdgeInsets = UIEdgeInsetsMake(10, 10, 10, 10);
    info.accessibilityLabel = T(@"从其他 App 分享导入");
    info.accessibilityHint = T(@"查看导入帮助");

    UIStackView *headRow = [[UIStackView alloc] initWithArrangedSubviews:@[head, info]];
    headRow.axis = UILayoutConstraintAxisHorizontal;
    headRow.spacing = 8.0;
    headRow.alignment = UIStackViewAlignmentCenter;

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[headRow, self.dropZone, self.fileScroll]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 16.0;
    [box setCustomSpacing:16.0 afterView:headRow];
    [box setCustomSpacing:16.0 afterView:self.dropZone];
    return OPCard(box);
}

- (UIView *)buildActionCard
{
    UILabel *head = OPHeader(@"wand.and.stars", @"2 · 处理");
    self.actionHeadLabel = head;

    self.modeControl = [[UISegmentedControl alloc] initWithItems:
                        @[T(@"仅去 OreUI"), T(@"去 OreUI + 注入"), T(@"仅光影")]];
    self.modeControl.translatesAutoresizingMaskIntoConstraints = NO;
    NSInteger savedMode = [[NSUserDefaults standardUserDefaults] integerForKey:@"OPLastMode"];
    if (savedMode < 0 || savedMode > OPShaderModeIndex) savedMode = 0;
    self.modeControl.selectedSegmentIndex = savedMode;
    if (@available(iOS 13.0, *)) {
        self.modeControl.selectedSegmentTintColor = OPCardBG();
    }
    [self.modeControl addTarget:self action:@selector(modeChanged) forControlEvents:UIControlEventValueChanged];

    /* 超大字号下，分段控件的标题不会跟着放大；换成两个可换行的按钮 */
    self.modeNormalButton = [self modeChoiceButton:0];
    self.modeInjectButton = [self modeChoiceButton:OPInjectModeIndex];
    self.modeShaderButton = [self modeChoiceButton:OPShaderModeIndex];
    self.modeButtons = [[UIStackView alloc] initWithArrangedSubviews:
                        @[self.modeNormalButton, self.modeInjectButton, self.modeShaderButton]];
    self.modeButtons.axis = UILayoutConstraintAxisVertical;
    self.modeButtons.spacing = 8.0;
    self.modeButtons.translatesAutoresizingMaskIntoConstraints = NO;
    self.modeContainer = [[UIStackView alloc] initWithArrangedSubviews:
                          @[self.modeControl, self.modeButtons]];
    self.modeContainer.axis = UILayoutConstraintAxisVertical;
    self.modeContainer.spacing = 8.0;
    self.modeContainer.translatesAutoresizingMaskIntoConstraints = NO;

    self.modeHint = OPLabel(@"", OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());

    self.shaderPackRow = [[OPSettingRow alloc] initWithFrame:CGRectZero];
    self.shaderPackRow.titleLabel.text = T(@"光影包");
    self.shaderPackRow.valueLabel.text = T(@"未选择（可选）");
    [self.shaderPackRow addTarget:self action:@selector(shaderPackTapped)
                 forControlEvents:UIControlEventTouchUpInside];

    self.bundleIDRow = [[OPSettingRow alloc] initWithFrame:CGRectZero];
    self.bundleIDRow.titleLabel.text = T(@"包名");
    [self.bundleIDRow addTarget:self action:@selector(bundleIDTapped)
               forControlEvents:UIControlEventTouchUpInside];

    self.compressionRow = [[OPSettingRow alloc] initWithFrame:CGRectZero];
    self.compressionRow.titleLabel.text = T(@"压缩");
    [self.compressionRow addTarget:self action:@selector(compressionTapped)
                  forControlEvents:UIControlEventTouchUpInside];

    self.classicStartButton = [self filledButton:@"开始处理" action:@selector(startTapped)];
    self.classicStartButton.hidden = OPModernUIEnabled();
    self.classicStartButton.accessibilityHint = T(@"处理当前选中的 IPA");
    self.detectButton = [self borderedButton:@"检测能否处理" action:@selector(detectTapped)];

    self.progress = [[UIProgressView alloc] initWithProgressViewStyle:UIProgressViewStyleDefault];
    self.progress.translatesAutoresizingMaskIntoConstraints = NO;
    self.progress.progress = 0.0;
    self.progress.progressTintColor = OPAccentColor();
    self.progress.trackTintColor = OPProgressTrackColor();
    self.progress.layer.cornerRadius = 3.0;
    self.progress.clipsToBounds = YES;
    self.progress.hidden = YES;
    self.progress.isAccessibilityElement = YES;
    self.progress.accessibilityLabel = T(@"处理进度");
    self.progress.accessibilityValue = @"0%";
    [self.progress.heightAnchor constraintEqualToConstant:6.0].active = YES;

    self.statusLabel = OPLabel(@"还没有 IPA，先在上面选一个。", OPFont(UIFontTextStyleFootnote, UIFontWeightRegular),
                               OPSecondaryLabelColor());

    /* 日志并进处理卡：只在处理后才会用到，放这里比单独一张卡更连贯 */
    self.logHeader = [[OPSettingRow alloc] initWithFrame:CGRectZero];
    self.logHeader.titleLabel.text = T(@"日志");
    self.logHeader.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightSemibold);
    self.logHeader.valueLabel.text = T(@"暂无日志");
    self.logHeader.chevronLabel.text = @"▸";
    [self.logHeader addTarget:self action:@selector(toggleLog) forControlEvents:UIControlEventTouchUpInside];

    self.logView = [[UITextView alloc] init];
    self.logView.translatesAutoresizingMaskIntoConstraints = NO;
    self.logView.editable = NO;
    self.logView.selectable = YES;
    self.logView.showsVerticalScrollIndicator = YES;
    self.logView.backgroundColor = [UIColor clearColor];
    self.logView.textColor = OPSecondaryLabelColor();
    self.logView.font = OPmonoFont(12.0);
    self.logView.adjustsFontForContentSizeCategory = YES;
    self.logView.textContainerInset = UIEdgeInsetsZero;
    self.logView.scrollEnabled = YES;
    self.logView.hidden = YES;
    self.logHeightConstraint = [self.logView.heightAnchor constraintEqualToConstant:0.0];
    self.logHeightConstraint.active = YES;

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[head, self.modeContainer, self.modeHint, self.shaderPackRow, self.bundleIDRow,
                          self.compressionRow, self.classicStartButton, self.detectButton, self.progress, self.statusLabel,
                          self.logHeader, self.logView]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 16.0;
    [box setCustomSpacing:8.0 afterView:head];
    [box setCustomSpacing:8.0 afterView:self.modeContainer];
    [box setCustomSpacing:24.0 afterView:self.modeHint];   /* 用留白分组，不再用细线 */
    [box setCustomSpacing:8.0 afterView:self.shaderPackRow];
    [box setCustomSpacing:8.0 afterView:self.bundleIDRow];
    [box setCustomSpacing:16.0 afterView:self.compressionRow];
    [box setCustomSpacing:8.0 afterView:self.classicStartButton];
    [box setCustomSpacing:16.0 afterView:self.detectButton];
    [box setCustomSpacing:8.0 afterView:self.progress];
    [box setCustomSpacing:24.0 afterView:self.statusLabel];
    [box setCustomSpacing:8.0 afterView:self.logHeader];
    [self updateModeStyleForContentSize];
    [self updateModeHint];
    [self updateShaderPackRow];
    [self updateBundleIDButton];
    [self updateCompressionButton];
    OPAddCardFiller(box);
    return OPCard(box);
}

- (void)updateBundleIDButton
{
    self.bundleIDRow.valueLabel.text = self.customBundleID.length
        ? self.customBundleID
        : T(@"原包名");
}

- (NSInteger)currentCompressionLevel
{
    NSInteger level = [[NSUserDefaults standardUserDefaults] integerForKey:@"OPCompressionLevel"];
    return (level == 1 || level == 9) ? level : 6;
}

- (NSString *)compressionLevelTitle:(NSInteger)level
{
    if (level == 1) return T(@"快速");
    if (level == 9) return T(@"更小");
    return T(@"标准");
}

- (void)updateCompressionButton
{
    self.compressionRow.valueLabel.text = [self compressionLevelTitle:[self currentCompressionLevel]];
}

- (void)applyCompressionLevel:(NSInteger)level
{
    level = (level == 1 || level == 9) ? level : 6;
    [[NSUserDefaults standardUserDefaults] setInteger:level forKey:@"OPCompressionLevel"];
    [self updateCompressionButton];
    OPDebug(@"压缩等级 -> %ld", (long)level);
}

- (OPChoiceSheet *)compressionSheet
{
    OPChoiceSheet *sheet = [[OPChoiceSheet alloc] init];
    sheet.sheetTitle = T(@"压缩");
    sheet.sheetSymbolName = @"archivebox.fill";
    sheet.sheetMessage = T(@"快速：更快完成，产物会稍大。\n标准：速度和体积平衡。\n更小：产物更小，耗时更长。");
    NSInteger current = [self currentCompressionLevel];
    NSMutableArray<OPChoiceItem *> *items = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSNumber *number in @[@1, @6, @9]) {
        NSInteger level = number.integerValue;
        OPChoiceItem *item = [[OPChoiceItem alloc] init];
        item.title = [self compressionLevelTitle:level];
        item.selected = (level == current);
        item.action = ^{ [weakSelf applyCompressionLevel:level]; };
        [items addObject:item];
    }
    sheet.items = items;
    return sheet;
}

- (void)compressionTapped
{
    OPChoiceSheet *sheet = [self compressionSheet];
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (NSArray<NSString *> *)bundleIDHistory
{
    NSArray *saved = [[NSUserDefaults standardUserDefaults] arrayForKey:@"OPBundleIDHistory"];
    return [saved isKindOfClass:[NSArray class]] ? saved : @[];
}

- (void)applyBundleID:(NSString *)value remember:(BOOL)remember
{
    self.customBundleID = value.length ? value : nil;
    [[NSUserDefaults standardUserDefaults] setObject:(value ?: @"") forKey:@"OPBundleID"];
    if (remember && value.length) {
        NSMutableArray *history = [[self bundleIDHistory] mutableCopy];
        [history removeObject:value];
        [history insertObject:value atIndex:0];
        while (history.count > 5) [history removeLastObject];
        [[NSUserDefaults standardUserDefaults] setObject:history forKey:@"OPBundleIDHistory"];
    }
    [self updateBundleIDButton];
    OPDebug(@"包名 -> %@", value.length ? value : @"(原包名)");
}

- (OPChoiceSheet *)bundleIDSheet
{
    OPChoiceSheet *sheet = [[OPChoiceSheet alloc] init];
    sheet.sheetTitle = T(@"包名");
    sheet.sheetSymbolName = @"shippingbox.fill";
    sheet.sheetMessage = T(@"换一个包名就能和原版 Minecraft 共存，常用的会记在这里");
    NSMutableArray<OPChoiceItem *> *items = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;

    OPChoiceItem *original = [[OPChoiceItem alloc] init];
    original.title = T(@"使用原包名");
    original.selected = self.customBundleID.length == 0;
    original.action = ^{ [weakSelf applyBundleID:nil remember:NO]; };
    [items addObject:original];

    NSArray<NSString *> *history = [self bundleIDHistory];
    for (NSString *bid in history) {
        OPChoiceItem *item = [[OPChoiceItem alloc] init];
        item.title = bid;
        item.selected = [bid isEqualToString:self.customBundleID ?: @""];
        item.action = ^{ [weakSelf applyBundleID:bid remember:NO]; };
        [items addObject:item];
    }

    OPChoiceItem *custom = [[OPChoiceItem alloc] init];
    custom.title = T(@"自定义…");
    custom.action = ^{ [weakSelf editCustomBundleID]; };
    [items addObject:custom];

    if (history.count) {
        OPChoiceItem *clear = [[OPChoiceItem alloc] init];
        clear.title = T(@"清除常用包名");
        clear.destructive = YES;
        clear.action = ^{
            [[NSUserDefaults standardUserDefaults] removeObjectForKey:@"OPBundleIDHistory"];
            [weakSelf appendLog:T(@"已清除常用包名")];
        };
        [items addObject:clear];
    }

    sheet.items = items;
    return sheet;
}

- (void)bundleIDTapped
{
    OPChoiceSheet *sheet = [self bundleIDSheet];
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)editCustomBundleID
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"自定义包名")
                                                               message:T(@"留空 = 使用原包名。改掉之后可以和原版 Minecraft 共存（两个图标）。")
                                                        preferredStyle:UIAlertControllerStyleAlert];
    [a addTextFieldWithConfigurationHandler:^(UITextField *tf) {
        tf.text = self.customBundleID ?: @"";
        tf.placeholder = @"com.mojang.minecraftpe";
        tf.autocapitalizationType = UITextAutocapitalizationTypeNone;
        tf.autocorrectionType = UITextAutocorrectionTypeNo;
        tf.keyboardType = UIKeyboardTypeURL;
        tf.clearButtonMode = UITextFieldViewModeWhileEditing;
    }];
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:T(@"好") style:UIAlertActionStyleDefault handler:^(UIAlertAction *action) {
        NSString *raw = a.textFields.firstObject.text ?: @"";
        NSString *value = [raw stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (value.length > 0 && ![value containsString:@"."]) {
            [weakSelf presentError:T(@"包名要像 com.example.minecraft 这样，至少包含一个点")
                              title:T(@"无法处理")];
            return;
        }
        [weakSelf applyBundleID:(value.length ? value : nil) remember:(value.length > 0)];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)modeChanged
{
    [[NSUserDefaults standardUserDefaults] setInteger:self.modeControl.selectedSegmentIndex
                                               forKey:@"OPLastMode"];
    if (OPModernUIEnabled()) {
        if (!OPReduceMotionEnabled()) {
            [self.actionCard layoutIfNeeded];
            [self updateModeChoiceStyles];
            [UIView transitionWithView:self.modeHint
                              duration:0.18
                               options:(UIViewAnimationOptionTransitionCrossDissolve |
                                        UIViewAnimationOptionAllowUserInteraction)
                            animations:^{ [self updateModeHint]; }
                            completion:^(BOOL finished) {
                OPAnimateIOSS15(0.30, 0.20, 0, ^{
                    [self.actionCard layoutIfNeeded];
                }, nil);
            }];
        } else {
            [self updateModeChoiceStyles];
            [self updateModeHint];
            [self.actionCard layoutIfNeeded];
        }
    } else {
        [self updateModeChoiceStyles];
        [self updateModeHint];
    }
    [self updateShaderPackRow];
    OPDebug(@"切换模式 -> %ld", (long)self.modeControl.selectedSegmentIndex);
}

- (UIButton *)modeChoiceButton:(NSInteger)mode
{
    UIButton *b = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    NSString *title = mode == OPInjectModeIndex ? T(@"去 OreUI + 注入")
                    : mode == OPShaderModeIndex ? T(@"仅光影")
                    : T(@"仅去 OreUI");
    [b setTitle:title
        forState:UIControlStateNormal];
    b.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightSemibold);
    OPConfigureButtonTitle(b);
    b.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    b.layer.cornerRadius = 12.0;
    if (@available(iOS 13.0, *)) b.layer.cornerCurve = @"continuous";
    b.tag = mode;
    [b addTarget:self action:@selector(modeChoiceTapped:) forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:50.0].active = YES;
    return b;
}

- (void)modeChoiceTapped:(UIButton *)sender
{
    NSInteger mode = sender.tag;
    if (mode < 0 || mode > OPShaderModeIndex) mode = 0;
    if (self.modeControl.selectedSegmentIndex == mode) return;
    self.modeControl.selectedSegmentIndex = mode;
    [self modeChanged];
}

- (void)updateModeChoiceStyles
{
    if (!self.modeNormalButton || !self.modeInjectButton || !self.modeShaderButton) return;
    NSInteger selected = self.modeControl.selectedSegmentIndex;
    for (UIButton *b in @[self.modeNormalButton, self.modeInjectButton, self.modeShaderButton]) {
        if (!b) continue;
        BOOL on = (b.tag == selected);
        b.backgroundColor = on ? OPAccentColor() : OPCardBG();
        [b setTitleColor:(on ? [UIColor whiteColor] : OPAccentColor())
                forState:UIControlStateNormal];
        b.layer.borderWidth = on ? 0.0 : 1.0;
        b.layer.borderColor = OPAccentColor().CGColor;
        b.accessibilityTraits = UIAccessibilityTraitButton |
            (on ? UIAccessibilityTraitSelected : 0);
    }
}

- (void)updateModeStyleForContentSize
{
    if (!self.modeControl || !self.modeButtons ||
        !self.modeNormalButton || !self.modeInjectButton || !self.modeShaderButton) return;
    BOOL accessibilityText = OPLargeTextLayout(self.traitCollection.preferredContentSizeCategory);
    BOOL compact = CGRectGetWidth(self.view.bounds) < 520.0;
    BOOL vertical = accessibilityText || compact;
    if (!OPModernUIEnabled()) {
        self.modeControl.hidden = NO;
        self.modeButtons.hidden = YES;
    } else {
        self.modeControl.hidden = YES;
        self.modeButtons.hidden = NO;
        self.modeButtons.axis = vertical ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
        self.modeButtons.distribution = vertical ? UIStackViewDistributionFill
                                                 : UIStackViewDistributionFillEqually;
        self.modeButtons.alignment = UIStackViewAlignmentFill;
        self.modeButtons.spacing = 8.0;
    }
    self.modeNormalButton.enabled = !self.busy;
    self.modeInjectButton.enabled = !self.busy;
    self.modeShaderButton.enabled = !self.busy;
    self.modeNormalButton.alpha = self.busy ? 0.45 : 1.0;
    self.modeInjectButton.alpha = self.busy ? 0.45 : 1.0;
    self.modeShaderButton.alpha = self.busy ? 0.45 : 1.0;
    [self updateModeChoiceStyles];
}

- (void)updateModeHint
{
    NSInteger mode = self.modeControl.selectedSegmentIndex;
    if (mode == OPShaderModeIndex) {
        self.modeHint.text = T(@"保留 OreUI，只注入 HynisLoader 加载光影。需要 iOS Metal 光影包；旧版 material 会自动转换到目标版本。产物未签名，重签后使用。");
    } else if (mode == OPInjectModeIndex) {
        self.modeHint.text = T(@"注入 3 个 dylib：HyniSign 让重签后的版本也能登录 Xbox 账号（已在未越狱设备实测），HyniSwizzleFPS 解锁帧率。如选择光影包，会校验并导出。产物未签名，用你的证书重签即可安装。");
    } else {
        self.modeHint.text = T(@"只改 8 字节，不注入任何文件。产物未签名，用你的证书重签即可安装（Sideloadly / AltStore / ESign）。");
    }
}

- (void)updateShaderPackRow
{
    if (!self.shaderPackRow) return;
    NSInteger mode = self.modeControl.selectedSegmentIndex;
    BOOL shows = (mode == OPInjectModeIndex || mode == OPShaderModeIndex);
    BOOL idle = !self.busy;
    self.shaderPackRow.hidden = !shows;
    self.shaderPackRow.enabled = shows && idle;
    self.shaderPackRow.alpha = (shows && idle) ? 1.0 : 0.45;
    if (self.shaderPackPath.length) {
        self.shaderPackRow.valueLabel.text = self.shaderPackPath.lastPathComponent;
    } else {
        self.shaderPackRow.valueLabel.text = T(@"未选择（可选）");
    }
}


- (void)toggleLog
{
    self.logExpanded = !self.logExpanded;
    [self applyLogStateAnimated:YES];
}

- (void)applyLogStateAnimated:(BOOL)animated
{
    self.logHeightConstraint.constant = self.logExpanded ? 220.0 : 0.0;
    NSString *chevron = self.logExpanded ? @"▾" : @"▸";
    if (animated && !OPReduceMotionEnabled()) {
        if (OPModernUIEnabled()) {
            [UIView transitionWithView:self.logHeader.chevronLabel
                              duration:0.18
                               options:(UIViewAnimationOptionTransitionCrossDissolve |
                                        UIViewAnimationOptionAllowUserInteraction)
                            animations:^{ self.logHeader.chevronLabel.text = chevron; }
                            completion:nil];
        } else {
            self.logHeader.chevronLabel.text = chevron;
        }
    } else {
        self.logHeader.chevronLabel.text = chevron;
    }
    if (self.logExpanded) self.logHeader.valueLabel.text = nil;
    void (^apply)(void) = ^{
        self.logView.hidden = !self.logExpanded;
        [self.view layoutIfNeeded];
    };
    void (^notify)(void) = ^{
        if (UIAccessibilityIsVoiceOverRunning()) {
            UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, self.logHeader);
        }
    };
    if (animated && !OPReduceMotionEnabled()) {
        OPAnimateIOSS15(0.32, 0.22, 0, apply, ^(BOOL finished) { notify(); });
    } else {
        apply();
        notify();
    }
}

/* ---- buttons ---- */

- (UIButton *)filledButton:(NSString *)title action:(SEL)action
{
    UIButton *b = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setTitle:T(title) forState:UIControlStateNormal];
    [b setTitleColor:[UIColor whiteColor] forState:UIControlStateNormal];
    b.titleLabel.font = OPFont(UIFontTextStyleHeadline, UIFontWeightSemibold);
    OPConfigureButtonTitle(b);
    b.backgroundColor = OPAccentColor();
    b.layer.cornerRadius = 12.0;
    if (@available(iOS 13.0, *)) b.layer.cornerCurve = @"continuous";
    b.contentEdgeInsets = UIEdgeInsetsMake(14, 16, 14, 16);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    [b.heightAnchor constraintGreaterThanOrEqualToConstant:50].active = YES;
    OPApplyModernButtonStyle(b, YES, 50.0);
    return b;
}

- (UIButton *)borderedButton:(NSString *)title action:(SEL)action
{
    UIButton *b = [[OPMultilineButton alloc] initWithFrame:CGRectZero];
    b.translatesAutoresizingMaskIntoConstraints = NO;
    [b setTitle:T(title) forState:UIControlStateNormal];
    [b setTitleColor:OPAccentColor() forState:UIControlStateNormal];
    b.titleLabel.font = OPFont(UIFontTextStyleBody, UIFontWeightSemibold);
    OPConfigureButtonTitle(b);
    b.layer.cornerRadius = 12.0;
    b.layer.borderWidth = 1.0;
    b.layer.borderColor = OPAccentColor().CGColor;
    b.contentEdgeInsets = UIEdgeInsetsMake(12, 16, 12, 16);
    [b addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    OPApplyModernButtonStyle(b, NO, 48.0);
    return b;
}

/* ---- scanning ---- */

- (void)rescan
{
    if (self.busy) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = OPDocumentsPath();
    NSError *e = nil;
    if (!docs.length) {
        self.files = @[];
        [self updateActionState];
        return;
    }
    NSMutableArray *ipas = [NSMutableArray array];
    if (self.presetFiles) {
        [ipas addObjectsFromArray:self.presetFiles];   /* 切语言时复用缓存，避免重新枚举目录 */
    } else {
        NSArray *items = [fm contentsOfDirectoryAtPath:docs error:&e];
        for (NSString *name in items) {
            if ([name.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
                [ipas addObject:[docs stringByAppendingPathComponent:name]];
            }
        }
    }
    if (self.selection.count) {
        NSMutableSet *alive = [NSMutableSet set];
        for (NSString *p in ipas) if ([self.selection containsObject:p]) [alive addObject:p];
        self.selection = [alive mutableCopy];
    }
    /* 文件元数据只读一次，排序比较器里不再反复访问磁盘。 */
    NSMutableDictionary<NSString *, NSDate *> *modDates = [NSMutableDictionary dictionary];
    NSMutableDictionary<NSString *, NSNumber *> *fileSizes = [NSMutableDictionary dictionary];
    for (NSString *path in ipas) {
        NSDictionary *attrs = [fm attributesOfItemAtPath:path error:NULL];
        NSDate *date = attrs[NSFileModificationDate];
        if (date) modDates[path] = date;
        NSNumber *size = attrs[NSFileSize];
        if (size) fileSizes[path] = size;
    }
    [ipas sortUsingComparator:^NSComparisonResult(NSString *a, NSString *b) {
        NSDate *da = modDates[a] ?: [NSDate distantPast];
        NSDate *db = modDates[b] ?: [NSDate distantPast];
        return [db compare:da];
    }];
    if (self.demoFiles.count) {
        NSMutableArray *demo = [NSMutableArray array];
        for (NSString *n in self.demoFiles) [demo addObject:[docs stringByAppendingPathComponent:n]];
        ipas = demo;
    }
    self.files = ipas;

    for (UIView *v in [self.fileList.arrangedSubviews copy]) {
        [self.fileList removeArrangedSubview:v];
        [v removeFromSuperview];
    }
    [self.rows removeAllObjects];

    if (ipas.count == 0) {
        self.emptyLabel = OPLabel(@"还没有 IPA，点上面的区域选一个吧。",
                                  OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());
        [self.fileList addArrangedSubview:self.emptyLabel];
        self.selectedPath = nil;
    } else {
        for (NSString *path in ipas) {
            OPFileRow *row = [[OPFileRow alloc] initWithFrame:CGRectZero];
            row.titleLabel.text = path.lastPathComponent;
            unsigned long long size = [fileSizes[path] unsignedLongLongValue];
            if (size == 0 && self.demoFiles.count) size = 734003200ULL + 12582912ULL * [self.files indexOfObject:path];
            NSString *lname = path.lastPathComponent;
            BOOL isOut = OPProductKind(lname) != nil;
            NSString *sizeText = OPHumanSize(size);
            if (isOut) {
                NSMutableAttributedString *sub = [[NSMutableAttributedString alloc]
                    initWithString:[sizeText stringByAppendingString:@"  "]
                            attributes:@{NSFontAttributeName: OPFont(UIFontTextStyleCaption1, UIFontWeightRegular),
                                         NSForegroundColorAttributeName: OPSecondaryLabelColor()}];
                [sub appendAttributedString:[[NSAttributedString alloc]
                    initWithString:[NSString stringWithFormat:@" %@ ", T(@"已处理")]
                            attributes:@{NSFontAttributeName: OPFont(UIFontTextStyleCaption2, UIFontWeightMedium),
                                         NSForegroundColorAttributeName: OPSecondaryLabelColor(),
                                         NSBackgroundColorAttributeName: [UIColor colorWithWhite:0.5 alpha:0.14]}]];
                row.subLabel.attributedText = sub;
            } else {
                row.subLabel.text = sizeText;
            }
            [row addTarget:self action:@selector(rowTapped:) forControlEvents:UIControlEventTouchUpInside];
            __weak typeof(self) weakSelf = self;
            row.onWillOpen = ^(OPFileRow *r) { [weakSelf closeOtherRowsExcept:r]; };
            row.onDelete = ^(OPFileRow *r) { [weakSelf deleteRow:r]; };
            row.onLongPress = ^(OPFileRow *r) {
                NSInteger idx = [weakSelf.rows indexOfObject:r];
                if (idx != NSNotFound && idx < (NSInteger)weakSelf.files.count) {
                    [weakSelf presentRowMenuForPath:weakSelf.files[idx] row:r];
                }
            };
            row.onShare = ^(OPFileRow *r) {
                NSInteger idx = [weakSelf.rows indexOfObject:r];
                if (idx != NSNotFound && idx < (NSInteger)weakSelf.files.count) {
                    [weakSelf sharePath:weakSelf.files[idx] fromRow:r];
                }
            };
            row.accessibilityLabel = [NSString stringWithFormat:@"%@, %@",
                                      row.titleLabel.text ?: @"",
                                      row.subLabel.text ?: @""];
            [self.fileList addArrangedSubview:row];
            [self.rows addObject:row];
            if (path != ipas.lastObject) {
                UIView *line = [self hairline];
                line.translatesAutoresizingMaskIntoConstraints = NO;
                [self.fileList addArrangedSubview:line];
            }
            if (self.selectedPath == nil && !isOut) self.selectedPath = path;
        }
        [self syncRowsForSelecting];
    }
    if (self.presetSelectedPath) {
        if ([ipas containsObject:self.presetSelectedPath]) self.selectedPath = self.presetSelectedPath;
        self.presetSelectedPath = nil;
    }
    self.presetFiles = nil;
    [self updateActionState];
    [self updateBatchBar];
}

- (void)importedFile:(NSNotification *)note
{
    NSString *path = note.object;
    if (![path isKindOfClass:[NSString class]]) return;
    if (self.busy) { self.pendingImport = path; [self appendLog:OPF(@"已导入 %@", path.lastPathComponent)]; return; }
    [self rescan];
    self.selectedPath = path;
    [self syncSelection];
    [self updateActionState];
    [self appendLog:OPF(@"已导入 %@", path.lastPathComponent)];
}

- (void)closeOtherRowsExcept:(OPFileRow *)row
{
    for (OPFileRow *r in self.rows) {
        if (r != row) [r closeSwipeAnimated:YES];
    }
    self.openRow = row;
}

- (void)deleteRow:(OPFileRow *)row
{
    if (self.busy) {
        [row closeSwipeAnimated:YES];
        [self presentError:T(@"处理中，先等这一轮结束再删") title:T(@"无法处理")];
        return;
    }
    NSUInteger idx = [self.rows indexOfObject:row];
    if (idx == NSNotFound || idx >= self.files.count) return;
    NSString *path = self.files[idx];
    NSError *err = nil;
    if (![[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
        [row closeSwipeAnimated:YES];
        [self presentError:OPF(@"删除失败：%@", err.localizedDescription ?: T(@"未知错误"))
                      title:T(@"删除失败")];
        return;
    }
    OPDebugUI(@"删除 %@（%.1f MB）", path.lastPathComponent,
              [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:NULL][NSFileSize] unsignedLongLongValue] / 1048576.0);
    NSString *docs = OPDocumentsPath();
    NSString *inboxTwin = [[docs stringByAppendingPathComponent:@"Inbox"]
                           stringByAppendingPathComponent:path.lastPathComponent];
    if ([[NSFileManager defaultManager] fileExistsAtPath:inboxTwin]) {
        [[NSFileManager defaultManager] removeItemAtPath:inboxTwin error:NULL];
        OPDebugIO(@"删除时一并清理 Inbox：%@", inboxTwin.lastPathComponent);
    }
    if ([path isEqualToString:self.selectedPath ?: @""]) self.selectedPath = nil;
    [self appendLog:OPF(@"已删除 %@", path.lastPathComponent)];
    self.openRow = nil;
    [self rescan];
    [self updateActionState];
}

- (void)rowTapped:(OPFileRow *)row
{
    if (row.swipeOpen) { [row closeSwipeAnimated:YES]; return; }
    NSUInteger idx = [self.rows indexOfObject:row];
    if (idx == NSNotFound || idx >= self.files.count) return;
    NSString *path = self.files[idx];
    if (self.selecting) {
        BOOL on = ![self.selection containsObject:path];
        if (on) [self.selection addObject:path];
        else [self.selection removeObject:path];
        [row setSelectedState:on animated:YES];
        [self updateBatchBar];
        if (OPModernUIEnabled() && UIAccessibilityIsVoiceOverRunning()) {
            UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, row);
            UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                            on ? T(@"已勾选") : T(@"未勾选"));
        }
        return;
    }
    BOOL modern = OPModernUIEnabled();
    if (modern && [path isEqualToString:self.selectedPath ?: @""]) {
        /* 新 UI 单选：再次点击当前目标即取消选择。 */
        self.selectedPath = nil;
    } else {
        self.selectedPath = path;
    }
    [self syncSelectionAnimated:YES];
    if (modern) [self updateActionStateAnimated:YES];
    else [self updateActionState];
    if (modern && UIAccessibilityIsVoiceOverRunning()) {
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, row);
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                        self.selectedPath.length ? T(@"已选择") : T(@"未选择"));
    }
}

- (void)presentRowMenuForPath:(NSString *)path row:(OPFileRow *)row
{
    if (self.busy || self.selecting) return;
    UIAlertController *sheet = [UIAlertController alertControllerWithTitle:path.lastPathComponent
                                                                   message:nil
                                                            preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    [sheet addAction:[UIAlertAction actionWithTitle:T(@"分享")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *a) {
        [weakSelf sharePath:path fromRow:row];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:T(@"删除")
                                              style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *a) {
        [weakSelf deleteRow:row];
    }]];
    [sheet addAction:[UIAlertAction actionWithTitle:T(@"取消")
                                              style:UIAlertActionStyleCancel
                                            handler:nil]];
    if (sheet.popoverPresentationController) {
        sheet.popoverPresentationController.sourceView = row;
        sheet.popoverPresentationController.sourceRect = row.bounds;
        sheet.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)syncSelection
{
    [self syncSelectionAnimated:NO];
}

- (void)syncSelectionAnimated:(BOOL)animated
{
    for (NSUInteger i = 0; i < self.rows.count; i++) {
        BOOL sel = (i < self.files.count) && [self.files[i] isEqualToString:self.selectedPath ?: @""];
        [self.rows[i] setSelectedState:sel animated:animated];
    }
}

- (void)updateActionState
{
    [self updateActionStateAnimated:NO];
}

- (void)updateActionStateAnimated:(BOOL)animated
{
    [self updateRightBarItems];
    if (!self.busy) {
        self.cancelItem.enabled = YES;
        OPCancelReset();
    }
    self.selectItem.enabled = !self.busy;
    if (self.busy) self.progress.hidden = NO;   /* 处理中进度条必须可见 */
    [self updateBatchBar];
    BOOL has = (self.selectedPath.length > 0) && !self.busy && !self.selecting;
    if (!self.busy) {
        if (self.files.count == 0) {
            self.statusLabel.text = T(@"还没有 IPA，先在上面选一个。");
        } else if (!self.selectedPath.length) {
            self.statusLabel.text = T(@"点一下列表里的 IPA 选中它。");
        } else if (!self.selecting) {
            self.statusLabel.text = OPF(@"已选：%@", self.selectedPath.lastPathComponent);
        }
    }
    if (self.workflowLabel) {
        if (self.selectedPath.length) {
            self.workflowLabel.text = self.busy
                ? OPF(@"正在处理：%@", self.selectedPath.lastPathComponent)
                : OPF(@"已选：%@", self.selectedPath.lastPathComponent);
        } else {
            self.workflowLabel.text = T(@"未选择");
        }
        BOOL accessibilityText =
            UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
        self.workflowLabel.hidden = accessibilityText && self.selectedPath.length > 0;
    }
    self.startButton.enabled = has;
    self.startButton.alpha = has ? 1.0 : 0.4;
    self.classicStartButton.enabled = has;
    self.classicStartButton.alpha = has ? 1.0 : 0.4;
    self.detectButton.enabled = has;
    self.detectButton.alpha = has ? 1.0 : 0.4;

    BOOL idle = !self.busy;
    /* 处理可能要几分钟：保持屏幕常亮，避免自动锁屏把 App 送进后台 */
    if ([UIApplication sharedApplication].idleTimerDisabled != !idle) {
        [UIApplication sharedApplication].idleTimerDisabled = !idle;
    }
    self.languageItem.enabled = idle;
    self.modernUISwitch.enabled = idle;
    self.modernUISwitch.alpha = idle ? 1.0 : 0.45;
    self.modeControl.enabled = idle;
    self.modeNormalButton.enabled = idle;
    self.modeInjectButton.enabled = idle;
    self.modeShaderButton.enabled = idle;
    self.modeNormalButton.alpha = idle ? 1.0 : 0.45;
    self.modeInjectButton.alpha = idle ? 1.0 : 0.45;
    self.modeShaderButton.alpha = idle ? 1.0 : 0.45;
    [self updateShaderPackRow];
    self.bundleIDRow.enabled = idle;
    self.bundleIDRow.alpha = idle ? 1.0 : 0.45;
    self.dropZone.enabled = idle;
    self.dropZone.alpha = idle ? 1.0 : 0.55;
    for (OPFileRow *r in self.rows) {
        r.userInteractionEnabled = idle;
        r.swipeEnabled = idle && !self.selecting;
    }
    [self applySelectionVisibilityAnimated:animated];
}

- (void)applySelectionVisibilityAnimated:(BOOL)animated
{
    BOOL showBar = self.selecting;
    BOOL showStart = !self.selecting;
    BOOL showStatus = !(self.selecting && !self.busy);
    BOOL reduce = OPReduceMotionEnabled();

    self.selectionTransitionID++;
    NSUInteger generation = self.selectionTransitionID;

    if (!animated || reduce) {
        [self.startButton.layer removeAllAnimations];
        [self.detectButton.layer removeAllAnimations];
        [self.statusLabel.layer removeAllAnimations];
        [self.batchBar.layer removeAllAnimations];
        self.startButton.hidden = !showStart;
        self.startButton.alpha = showStart ? (self.startButton.enabled ? 1.0 : 0.4) : 1.0;
        self.detectButton.hidden = !showStart;
        self.detectButton.alpha = showStart ? (self.detectButton.enabled ? 1.0 : 0.4) : 1.0;
        self.statusLabel.hidden = !showStatus;
        self.statusLabel.alpha = 1.0;
        self.workflowBar.hidden =
            showBar || self.selectedPath.length == 0 || !OPModernUIEnabled();
        self.workflowBar.alpha = 1.0;
        self.workflowBar.transform = CGAffineTransformIdentity;
        self.classicStartButton.hidden = showBar || OPModernUIEnabled();
        self.classicStartButton.alpha = self.classicStartButton.enabled ? 1.0 : 0.4;
        self.batchBar.hidden = !showBar;
        self.batchBar.alpha = 1.0;
        self.batchBar.transform = CGAffineTransformIdentity;
        [self updateScrollInsets];
        return;
    }

    /* 新 UI 单选：未选择 IPA 时底部主操作条滑下去，选择后滑上来。 */
    if (OPModernUIEnabled() && !showBar && !self.selecting && self.batchBar.hidden) {
        BOOL shouldShow = self.selectedPath.length > 0;
        BOOL barHidden = self.workflowBar.hidden;
        BOOL barAtRest = !barHidden && self.workflowBar.alpha > 0.99 &&
                         CGAffineTransformIsIdentity(self.workflowBar.transform);

        self.startButton.hidden = NO;
        self.startButton.alpha = self.startButton.enabled ? 1.0 : 0.4;
        self.detectButton.hidden = NO;
        self.detectButton.alpha = self.detectButton.enabled ? 1.0 : 0.4;
        self.statusLabel.hidden = NO;
        self.statusLabel.alpha = 1.0;
        self.classicStartButton.hidden = YES;
        self.classicStartButton.alpha = self.classicStartButton.enabled ? 1.0 : 0.4;

        if ((!shouldShow && barHidden) || (shouldShow && barAtRest)) {
            [self updateScrollInsets];
            return;
        }

        CGFloat barHeight = MAX(64.0, CGRectGetHeight(self.workflowBar.bounds));
        if (shouldShow) {
            if (barHidden) {
                self.workflowBar.hidden = NO;
                self.workflowBar.alpha = 1.0;
                self.workflowBar.transform = CGAffineTransformMakeTranslation(0, barHeight);
            }
            self.workflowBar.userInteractionEnabled = YES;
            [UIView animateWithDuration:0.24
                                  delay:0
                                options:(UIViewAnimationOptionCurveEaseOut |
                                         UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionAllowUserInteraction)
                             animations:^{
                self.workflowBar.alpha = 1.0;
                self.workflowBar.transform = CGAffineTransformIdentity;
            } completion:^(BOOL finished) {
                if (generation == self.selectionTransitionID) [self updateScrollInsets];
            }];
        } else {
            self.workflowBar.userInteractionEnabled = NO;
            [UIView animateWithDuration:0.20
                                  delay:0
                                options:(UIViewAnimationOptionCurveEaseIn |
                                         UIViewAnimationOptionBeginFromCurrentState |
                                         UIViewAnimationOptionAllowUserInteraction)
                             animations:^{
                self.workflowBar.alpha = 0.0;
                self.workflowBar.transform =
                    CGAffineTransformMakeTranslation(0, barHeight);
            } completion:^(BOOL finished) {
                if (generation != self.selectionTransitionID) return;
                if (self.selectedPath.length > 0 || self.selecting) return;
                self.workflowBar.hidden = YES;
                self.workflowBar.alpha = 1.0;
                self.workflowBar.transform = CGAffineTransformIdentity;
                self.workflowBar.userInteractionEnabled = YES;
                [self updateScrollInsets];
            }];
        }
        return;
    }

    if (showBar) {
        /* 进入多选：底部操作条滑入，主操作区和单文件状态淡出后再收起 */
        self.workflowBar.hidden = YES;
        self.classicStartButton.hidden = YES;
        if (self.batchBar.hidden) {
            self.batchBar.hidden = NO;
            self.batchBar.alpha = 0.0;
            self.batchBar.transform = CGAffineTransformMakeTranslation(0, 18.0);
        }
        if (self.startButton.hidden) {
            self.startButton.hidden = NO;
            self.startButton.alpha = 0.0;
        }
        if (self.detectButton.hidden) {
            self.detectButton.hidden = NO;
            self.detectButton.alpha = 0.0;
        }
        if (self.statusLabel.hidden) {
            self.statusLabel.hidden = NO;
            self.statusLabel.alpha = 0.0;
        }
        OPAnimateIOSS15(0.28, 0.18,
                        (UIViewAnimationOptionCurveEaseOut |
                         UIViewAnimationOptionBeginFromCurrentState |
                         UIViewAnimationOptionAllowUserInteraction),
                        ^{
            self.batchBar.alpha = 1.0;
            self.batchBar.transform = CGAffineTransformIdentity;
            self.startButton.alpha = 0.0;
            self.detectButton.alpha = 0.0;
            self.statusLabel.alpha = 0.0;
        }, ^(BOOL finished) {
            if (generation != self.selectionTransitionID || !self.selecting) return;
            self.startButton.hidden = YES;
            self.detectButton.hidden = YES;
            self.statusLabel.hidden = YES;
            self.startButton.alpha = 1.0;
            self.detectButton.alpha = 1.0;
            self.statusLabel.alpha = 1.0;
            OPAnimateIOSS15(0.30, 0.16,
                            (UIViewAnimationOptionCurveEaseInOut |
                             UIViewAnimationOptionBeginFromCurrentState |
                             UIViewAnimationOptionAllowUserInteraction),
                            ^{
                [self.view layoutIfNeeded];
            }, ^(BOOL finished) {
                if (generation == self.selectionTransitionID) [self updateScrollInsets];
            });
        });
        return;
    }

    /* 退出多选：底部操作条滑出，主操作区和单文件状态淡入并展开 */
    self.workflowBar.hidden = YES;
    if (!OPModernUIEnabled()) {
        self.classicStartButton.hidden = NO;
        self.classicStartButton.alpha = self.classicStartButton.enabled ? 1.0 : 0.4;
    }
    if (self.batchBar.hidden) {
        self.batchBar.hidden = NO;
        self.batchBar.alpha = 0.0;
        self.batchBar.transform = CGAffineTransformMakeTranslation(0, 18.0);
    }
    if (self.startButton.hidden) {
        self.startButton.hidden = NO;
        self.startButton.alpha = 0.0;
    }
    if (self.detectButton.hidden) {
        self.detectButton.hidden = NO;
        self.detectButton.alpha = 0.0;
    }
    if (self.statusLabel.hidden) {
        self.statusLabel.hidden = NO;
        self.statusLabel.alpha = 0.0;
    }
    CGFloat startTarget = self.startButton.enabled ? 1.0 : 0.4;
    CGFloat detectTarget = self.detectButton.enabled ? 1.0 : 0.4;
    OPAnimateIOSS15(0.34, 0.24,
                    (UIViewAnimationOptionCurveEaseOut |
                     UIViewAnimationOptionBeginFromCurrentState |
                     UIViewAnimationOptionAllowUserInteraction),
                    ^{
        self.startButton.alpha = startTarget;
        self.detectButton.alpha = detectTarget;
        self.statusLabel.alpha = 1.0;
        self.batchBar.alpha = 0.0;
        self.batchBar.transform = CGAffineTransformMakeTranslation(0, 18.0);
        [self.view layoutIfNeeded];
    }, ^(BOOL finished) {
        if (generation != self.selectionTransitionID || self.selecting) return;
        self.batchBar.hidden = YES;
        self.batchBar.alpha = 1.0;
        self.batchBar.transform = CGAffineTransformIdentity;
        self.workflowBar.hidden =
            (self.selectedPath.length == 0 || self.selecting || !OPModernUIEnabled());
        [self updateScrollInsets];
    });
}

- (void)updateRightBarItems
{
    if (self.busy) {
        self.navigationItem.rightBarButtonItems = @[self.cancelItem];
    } else {
        self.navigationItem.rightBarButtonItems = @[self.refreshItem,
            self.selecting ? self.selectDoneItem : self.selectItem];
    }
}

- (void)cancelTapped
{
    if (!self.busy || !self.cancelItem.enabled) return;
    self.cancelling = YES;
    self.cancelItem.enabled = NO;
    OPCancelRequest();
    self.statusLabel.text = T(@"正在取消…");
    [self appendLog:T(@"正在取消…")];
    OPDebugUI(@"用户请求取消处理");
}

- (void)beginProgressTrackingWithContext:(NSString *)context announcement:(NSString *)announcement
{
    [self.progressTimer invalidate];
    self.progressTracking = YES;
    self.cancelling = NO;
    self.progressStartTime = CFAbsoluteTimeGetCurrent();
    self.lastProgressValue = 0.0f;
    self.smoothedETA = 0;
    self.lastAnnouncedProgressBucket = 0;
    self.progressContextText = context;
    self.progressStepText = T(@"准备中…");
    self.progressTimeText = nil;
    self.progress.accessibilityValue = @"0%";
    [self updateProgressTime];
    __weak typeof(self) weakSelf = self;
    self.progressTimer = [NSTimer timerWithTimeInterval:1.0 repeats:YES block:^(NSTimer *timer) {
        [weakSelf progressTimerFired:timer];
    }];
    [[NSRunLoop mainRunLoop] addTimer:self.progressTimer forMode:NSRunLoopCommonModes];
    if (announcement.length) [self announce:announcement];
}

- (void)stopProgressTracking
{
    self.progressTracking = NO;
    self.cancelling = NO;
    [self.progressTimer invalidate];
    self.progressTimer = nil;
    self.progressContextText = nil;
    self.progressStepText = nil;
    self.progressTimeText = nil;
    self.lastProgressValue = 0.0f;
    self.smoothedETA = 0;
    self.lastAnnouncedProgressBucket = 0;
}

- (void)progressTimerFired:(NSTimer *)timer
{
    if (!self.busy || !self.progressTracking) {
        [timer invalidate];
        return;
    }
    if (self.cancelling) return;
    [self updateProgressTime];
}

- (void)updateProgressTime
{
    if (!self.progressTracking) return;
    NSTimeInterval elapsed = CFAbsoluteTimeGetCurrent() - self.progressStartTime;
    if (elapsed < 0) elapsed = 0;
    float p = self.lastProgressValue;
    if (p < 0.0f) p = 0.0f;
    if (p > 1.0f) p = 1.0f;
    NSString *remaining = T(@"计算中…");
    if (p >= 0.05f && elapsed >= 2.0) {
        NSTimeInterval eta = elapsed * (1.0 - p) / p;
        if (eta < 0) eta = 0;
        if (eta > 99.0 * 3600.0) eta = 99.0 * 3600.0;
        /* 变快时立即采用更小的估计，变慢时再平滑，避免剩余时间“不肯下降”。 */
        if (self.smoothedETA <= 0 || eta < self.smoothedETA) self.smoothedETA = eta;
        else self.smoothedETA = self.smoothedETA * 0.7 + eta * 0.3;
        remaining = OPDurationString(self.smoothedETA, YES);
        if (p >= 0.995f) remaining = OPDurationString(0, YES);
    }
    self.progressTimeText = OPF(@"已用 %@ · 预计剩余 %@", OPDurationString(elapsed, NO), remaining);
    [self updateBusyStatusLabel];
}

- (void)updateBusyStatusLabel
{
    if (!self.busy || self.cancelling) return;
    NSMutableArray<NSString *> *lines = [NSMutableArray array];
    if (self.progressContextText.length) [lines addObject:self.progressContextText];
    if (self.progressStepText.length) [lines addObject:self.progressStepText];
    if (self.progressTimeText.length) [lines addObject:self.progressTimeText];
    self.statusLabel.text = [lines componentsJoinedByString:@"\n"];
}

- (void)announce:(NSString *)text
{
    if (text.length == 0 || !UIAccessibilityIsVoiceOverRunning()) return;
    UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification, text);
}

- (void)announceProgressIfNeeded:(float)overall
{
    if (!UIAccessibilityIsVoiceOverRunning()) return;
    NSInteger bucket = (NSInteger)floorf(overall * 4.0f);
    if (bucket < 1) return;
    if (bucket > 3) bucket = 3;   /* 100% 的播报留给完成状态 */
    if (bucket <= self.lastAnnouncedProgressBucket) return;
    self.lastAnnouncedProgressBucket = bucket;
    [self announce:OPF(@"处理进度 %d%%", (int)(bucket * 25))];
}

/* ---- actions ---- */

- (void)buildWorkflowBar
{
    UIView *bar = [[UIView alloc] init];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = OPCardBG();
    bar.hidden = YES;
    bar.layer.shadowColor = [UIColor blackColor].CGColor;
    bar.layer.shadowOpacity = 0.10f;
    bar.layer.shadowRadius = 12.0f;
    bar.layer.shadowOffset = CGSizeMake(0, -3);
    BOOL floating = OPModernUIEnabled();
    CGFloat sideInset = 0.0;
    CGFloat bottomInset = 0.0;
    if (floating) {
        sideInset = 16.0;
        bottomInset = 8.0;
        bar.layer.cornerRadius = 22.0;
        if (@available(iOS 13.0, *)) bar.layer.cornerCurve = @"continuous";
        bar.layer.shadowOpacity = 0.16f;
        bar.layer.shadowRadius = 18.0f;
        bar.layer.shadowOffset = CGSizeMake(0, -6);
    }

    self.workflowLabel = OPLabel(@"", OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                                 OPLabelColor());
    self.workflowLabel.lineBreakMode = NSLineBreakByTruncatingMiddle;
    self.workflowLabel.numberOfLines = 1;
    [self.workflowLabel setContentHuggingPriority:UILayoutPriorityDefaultLow
                                           forAxis:UILayoutConstraintAxisHorizontal];
    [self.workflowLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                         forAxis:UILayoutConstraintAxisHorizontal];

    self.startButton = [self filledButton:@"开始处理" action:@selector(startTapped)];
    self.startButton.accessibilityHint = T(@"处理当前选中的 IPA");
    [self.startButton setContentHuggingPriority:UILayoutPriorityRequired
                                         forAxis:UILayoutConstraintAxisHorizontal];
    [self.startButton setContentCompressionResistancePriority:UILayoutPriorityRequired
                                                       forAxis:UILayoutConstraintAxisHorizontal];

    self.workflowRow = [[UIStackView alloc] initWithArrangedSubviews:
                        @[self.workflowLabel, self.startButton]];
    self.workflowRow.axis = UILayoutConstraintAxisHorizontal;
    self.workflowRow.alignment = UIStackViewAlignmentCenter;
    self.workflowRow.spacing = 16.0;
    self.workflowRow.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:self.workflowRow];
    [self.view addSubview:bar];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [self.workflowRow.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [self.workflowRow.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
        [self.workflowRow.topAnchor constraintEqualToAnchor:bar.topAnchor constant:8],
        [self.workflowRow.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-8],
    ]];
    if (floating) {
        NSLayoutConstraint *width = [bar.widthAnchor constraintEqualToAnchor:self.view.widthAnchor
                                                                   constant:-sideInset * 2.0];
        width.priority = 999.0;
        [constraints addObjectsFromArray:@[
            [bar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [bar.widthAnchor constraintLessThanOrEqualToConstant:720.0],
            width,
            [bar.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:sideInset],
            [bar.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-sideInset],
            [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-bottomInset],
        ]];
    } else {
        [constraints addObjectsFromArray:@[
            [bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    self.workflowBar = bar;
    [self updateWorkflowBarLayoutForContentSize];
}

- (void)updateWorkflowBarLayoutForContentSize
{
    if (!self.workflowRow) return;
    BOOL large = OPLargeTextLayout(self.traitCollection.preferredContentSizeCategory);
    BOOL accessibilityText =
        UIContentSizeCategoryIsAccessibilityCategory(self.traitCollection.preferredContentSizeCategory);
    self.workflowLabel.hidden = accessibilityText && self.selectedPath.length > 0;
    self.workflowRow.axis = large ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    self.workflowRow.alignment = large ? UIStackViewAlignmentFill : UIStackViewAlignmentCenter;
    self.workflowRow.spacing = large ? 8.0 : 16.0;
    self.workflowLabel.numberOfLines = 1;
    self.workflowLabel.textAlignment = large ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    [self updateScrollInsets];
}

- (void)buildBatchBar
{
    UIView *bar = [[UIView alloc] init];
    bar.translatesAutoresizingMaskIntoConstraints = NO;
    bar.backgroundColor = OPCardBG();
    bar.hidden = YES;
    bar.layer.shadowColor = [UIColor blackColor].CGColor;
    bar.layer.shadowOpacity = 0.10f;
    bar.layer.shadowRadius = 12.0f;
    bar.layer.shadowOffset = CGSizeMake(0, -3);
    BOOL floating = NO;
    CGFloat sideInset = 0.0;
    CGFloat bottomInset = 0.0;
    if (OPModernUIEnabled()) {
        floating = YES;
        sideInset = 16.0;
        bottomInset = 8.0;
        bar.layer.cornerRadius = 22.0;
        if (@available(iOS 13.0, *)) bar.layer.cornerCurve = @"continuous";
        bar.layer.shadowOpacity = 0.16f;
        bar.layer.shadowRadius = 18.0f;
        bar.layer.shadowOffset = CGSizeMake(0, -6);
    }

    self.batchLabel = OPLabel(@"", OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold), OPLabelColor());
    [self.batchLabel setContentHuggingPriority:UILayoutPriorityDefaultLow
                                       forAxis:UILayoutConstraintAxisHorizontal];
    [self.batchLabel setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                     forAxis:UILayoutConstraintAxisHorizontal];
    self.batchProcessButton = [self filledButton:@"处理选中" action:@selector(batchProcessTapped)];
    self.batchDeleteButton = [self borderedButton:@"删除选中" action:@selector(batchDeleteTapped)];
    if (OPModernUIEnabled()) {
        [self.batchDeleteButton setTitleColor:OPRedColor() forState:UIControlStateNormal];
        self.batchDeleteButton.backgroundColor = [OPRedColor() colorWithAlphaComponent:0.12];
    }
    for (UIButton *b in @[self.batchProcessButton, self.batchDeleteButton]) {
        [b setContentHuggingPriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
        [b setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh forAxis:UILayoutConstraintAxisHorizontal];
    }
    self.batchButtonRow = [[UIStackView alloc] initWithArrangedSubviews:
                           @[self.batchProcessButton, self.batchDeleteButton]];
    self.batchButtonRow.axis = UILayoutConstraintAxisHorizontal;
    self.batchButtonRow.spacing = 10.0;
    self.batchButtonRow.distribution = UIStackViewDistributionFillEqually;
    self.batchButtonRow.translatesAutoresizingMaskIntoConstraints = NO;
    [self.batchButtonRow setContentHuggingPriority:UILayoutPriorityDefaultHigh
                                           forAxis:UILayoutConstraintAxisHorizontal];
    [self.batchButtonRow setContentCompressionResistancePriority:UILayoutPriorityDefaultHigh
                                                         forAxis:UILayoutConstraintAxisHorizontal];

    self.batchRow = [[UIStackView alloc] initWithArrangedSubviews:
                     @[self.batchLabel, self.batchButtonRow]];
    self.batchRow.axis = UILayoutConstraintAxisHorizontal;
    self.batchRow.spacing = 10.0;
    self.batchRow.alignment = UIStackViewAlignmentCenter;
    self.batchRow.translatesAutoresizingMaskIntoConstraints = NO;
    [bar addSubview:self.batchRow];
    [self.view addSubview:bar];

    UILayoutGuide *safe = self.view.safeAreaLayoutGuide;
    NSMutableArray<NSLayoutConstraint *> *constraints = [NSMutableArray arrayWithArray:@[
        [self.batchRow.leadingAnchor constraintEqualToAnchor:bar.leadingAnchor constant:16],
        [self.batchRow.trailingAnchor constraintEqualToAnchor:bar.trailingAnchor constant:-16],
        [self.batchRow.topAnchor constraintEqualToAnchor:bar.topAnchor constant:10],
        [self.batchRow.bottomAnchor constraintEqualToAnchor:bar.bottomAnchor constant:-10],
    ]];
    if (floating) {
        NSLayoutConstraint *width = [bar.widthAnchor constraintEqualToAnchor:self.view.widthAnchor
                                                                   constant:-sideInset * 2.0];
        width.priority = 999.0;
        [constraints addObjectsFromArray:@[
            [bar.centerXAnchor constraintEqualToAnchor:self.view.centerXAnchor],
            [bar.widthAnchor constraintLessThanOrEqualToConstant:720.0],
            width,
            [bar.leadingAnchor constraintGreaterThanOrEqualToAnchor:self.view.leadingAnchor constant:sideInset],
            [bar.trailingAnchor constraintLessThanOrEqualToAnchor:self.view.trailingAnchor constant:-sideInset],
            [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor constant:-bottomInset],
        ]];
    } else {
        [constraints addObjectsFromArray:@[
            [bar.leadingAnchor constraintEqualToAnchor:self.view.leadingAnchor],
            [bar.trailingAnchor constraintEqualToAnchor:self.view.trailingAnchor],
            [bar.bottomAnchor constraintEqualToAnchor:safe.bottomAnchor],
        ]];
    }
    [NSLayoutConstraint activateConstraints:constraints];
    self.batchBar = bar;
    [self updateBatchBarLayoutForContentSize];
}

- (void)updateBatchBarLayoutForContentSize
{
    if (!self.batchRow) return;
    BOOL large = OPLargeTextLayout(self.traitCollection.preferredContentSizeCategory);
    self.batchRow.axis = large ? UILayoutConstraintAxisVertical : UILayoutConstraintAxisHorizontal;
    self.batchRow.alignment = large ? UIStackViewAlignmentFill : UIStackViewAlignmentCenter;
    self.batchRow.spacing = large ? 8.0 : 10.0;
    self.batchLabel.textAlignment = large ? NSTextAlignmentCenter : NSTextAlignmentLeft;
    [self updateScrollInsets];
}

- (void)toggleSelecting
{
    if (self.busy) return;
    self.selecting = !self.selecting;
    OPDebugUI(@"多选模式 %@", self.selecting ? @"进入" : @"退出");
    if (!self.selecting) [self.selection removeAllObjects];
    [self syncRowsForSelecting];
    [self updateActionStateAnimated:YES];
    if (OPModernUIEnabled() && UIAccessibilityIsVoiceOverRunning()) {
        UIView *target = self.selecting ? self.batchBar : (self.workflowBar ?: self.view);
        UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification, target);
        UIAccessibilityPostNotification(UIAccessibilityAnnouncementNotification,
                                        self.selecting ? T(@"多选模式") : T(@"单选模式"));
    }
}

- (void)syncRowsForSelecting
{
    for (NSUInteger i = 0; i < self.rows.count; i++) {
        OPFileRow *row = self.rows[i];
        [row closeSwipeAnimated:NO];
        row.swipeEnabled = !self.selecting;
        [row setSelectionCircleStyle:self.selecting];
        if (i < self.files.count) {
            NSString *path = self.files[i];
            BOOL on = self.selecting ? [self.selection containsObject:path]
                                     : [path isEqualToString:self.selectedPath ?: @""];
            [row setSelectedState:on];
        }
    }
}

- (void)updateBatchBar
{
    if (self.selecting) {
        self.batchLabel.text = OPF(@"已选 %lu 个", (unsigned long)self.selection.count);
        BOOL has = self.selection.count > 0 && !self.busy;
        self.batchProcessButton.enabled = has;
        self.batchDeleteButton.enabled = has;
        self.batchProcessButton.alpha = has ? 1.0 : 0.4;
        self.batchDeleteButton.alpha = has ? 1.0 : 0.4;
    } else {
        /* 退出多选的滑出动画期间也禁止误触 */
        self.batchProcessButton.enabled = NO;
        self.batchDeleteButton.enabled = NO;
        self.batchProcessButton.alpha = 0.4;
        self.batchDeleteButton.alpha = 0.4;
    }
    self.batchBar.userInteractionEnabled = self.selecting;
    [self updateScrollInsets];
}

- (NSArray<NSString *> *)selectedPaths
{
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *path in self.files) {
        if ([self.selection containsObject:path]) [out addObject:path];
    }
    return out;
}

- (void)batchProcessTapped
{
    if (self.busy) return;
    NSInteger mode = self.modeControl.selectedSegmentIndex;
    if (mode != 0 && self.shaderPackPath.length > 0) {
        [self presentError:T(@"批量处理暂不支持光影包，请逐个 IPA 处理") title:T(@"无法处理")];
        return;
    }
    NSMutableArray *todo = [NSMutableArray array];
    for (NSString *path in [self selectedPaths]) {
        NSString *kind = OPProductKind(path.lastPathComponent);
        if (kind && (mode != OPShaderModeIndex || [kind isEqualToString:OPProductSuffix(NO, YES)] ||
                     [kind isEqualToString:OPProductSuffix(NO, NO)])) continue;
        [todo addObject:path];
    }
    if (todo.count == 0) {
        [self presentError:T(@"选中的都是处理过的产物，先选原始 IPA") title:T(@"无法处理")];
        return;
    }

    NSMutableArray<NSNumber *> *weights = [NSMutableArray arrayWithCapacity:todo.count];
    self.batchWeightTotal = 0;
    self.batchWeightDone = 0;
    self.batchWeightCurrent = 0;
    for (NSString *path in todo) {
        unsigned long long size = [[[NSFileManager defaultManager]
            attributesOfItemAtPath:path error:NULL][NSFileSize] unsignedLongLongValue];
        if (size == 0) size = 1;
        [weights addObject:@(size)];
        self.batchWeightTotal += size;
    }

    NSArray<NSString *> *dylibs = mode == OPShaderModeIndex ? OPHynisLoaderPaths()
        : (mode == OPInjectModeIndex ? OPDylibPaths() : @[]);
    if (mode == OPShaderModeIndex && dylibs.count == 0) {
        [self presentError:T(@"App 内没有找到 libhynisloader.dylib，无法注入光影") title:T(@"无法处理")];
        return;
    }
    NSString *bundleID = self.customBundleID;
    NSInteger compressionLevel = [self currentCompressionLevel];

    self.busy = YES;
    self.batchRunning = YES;
    OPCancelReset();
    self.cancelItem.enabled = YES;
    self.batchIndex = 0;
    self.batchTotal = todo.count;
    [self updateActionState];
    [self updateBatchBar];
    self.progress.hidden = NO;
    self.progress.progress = 0.0;
    [self appendLog:OPF(@"批量开始：%lu 个包", (unsigned long)todo.count)];
    [self beginProgressTrackingWithContext:OPF(@"批量开始：%lu 个包", (unsigned long)todo.count)
                              announcement:OPF(@"批量开始：%lu 个包", (unsigned long)todo.count)];
    OPDebugUI(@"批量处理开始：%lu 个，注入=%lu，包名=%@", (unsigned long)todo.count,
              (unsigned long)dylibs.count, bundleID ?: @"(原包名)");

    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSUInteger okCount = 0;
        NSMutableArray<NSArray *> *failures = [NSMutableArray array];
        BOOL cancelled = NO;
        unsigned long long doneWeight = 0;
        for (NSUInteger i = 0; i < todo.count; i++) {
            if (OPCancelRequested()) { cancelled = YES; break; }
            NSString *path = todo[i];
            NSString *name = path.lastPathComponent;
            dispatch_async(dispatch_get_main_queue(), ^{
                weakSelf.batchIndex = i;
                weakSelf.batchTotal = todo.count;
                weakSelf.batchWeightDone = doneWeight;
                weakSelf.batchWeightCurrent = [weights[i] unsignedLongLongValue];
                weakSelf.progressContextText = OPF(@"批量处理 %lu/%lu：%@",
                                                   (unsigned long)(i + 1), (unsigned long)todo.count, name);
                [weakSelf updateBusyStatusLabel];
                [weakSelf appendLog:OPF(@"▶︎ %@", name)];
                OPDebugUI(@"批量 %lu/%lu → %@", (unsigned long)(i + 1), (unsigned long)todo.count, name);
            });
            OPEngine *eng = [[OPEngine alloc] init];
            eng.delegate = weakSelf;
            eng.compressionLevel = (int)compressionLevel;
            NSString *err = nil;
            NSString *out = mode == OPShaderModeIndex
                ? [eng patchIPA:path dylibs:dylibs bundleID:bundleID removeOreUI:NO error:&err]
                : [eng patchIPA:path dylibs:dylibs bundleID:bundleID error:&err];
            if (eng.cancelled) { cancelled = YES; break; }
            if (out) okCount++;
            else [failures addObject:@[name, err ?: @"?"]];
            doneWeight += [weights[i] unsignedLongLongValue];
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            weakSelf.batchRunning = NO;
            weakSelf.busy = NO;
            [weakSelf stopProgressTracking];
            for (NSArray *f in failures) [weakSelf appendLog:OPF(@"✗ %@：%@", f[0], f[1])];
            NSString *finalStatus = nil;
            if (cancelled) {
                finalStatus = T(@"已取消");
                [weakSelf appendLog:T(@"已取消")];
            } else {
                [weakSelf.progress setProgress:1.0 animated:YES];
                weakSelf.progress.accessibilityValue = @"100%";
                finalStatus = OPF(@"批量完成：成功 %lu，失败 %lu",
                                  (unsigned long)okCount, (unsigned long)failures.count);
                [weakSelf appendLog:T(@"处理完成 ✓")];
            }
            [weakSelf toggleSelecting];
            [weakSelf rescan];
            [weakSelf updateActionState];
            weakSelf.statusLabel.text = finalStatus;
            [weakSelf announce:finalStatus];
        });
    });
}

- (void)batchDeleteTapped
{
    if (self.busy) return;
    NSArray<NSString *> *paths = [self selectedPaths];
    if (paths.count == 0) return;

    UIAlertController *a = [UIAlertController
        alertControllerWithTitle:OPF(@"删除 %lu 个文件？", (unsigned long)paths.count)
                         message:T(@"会从本应用里删掉选中的 IPA，不可恢复。")
                  preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:T(@"删除") style:UIAlertActionStyleDestructive
                                      handler:^(UIAlertAction *action) {
        NSUInteger removed = 0;
        NSError *err = nil;
        NSString *docsDir = OPDocumentsPath();
        NSString *inboxDir = [docsDir stringByAppendingPathComponent:@"Inbox"];
        for (NSString *path in paths) {
            NSString *twin = [inboxDir stringByAppendingPathComponent:path.lastPathComponent];
            if ([[NSFileManager defaultManager] fileExistsAtPath:twin]) {
                [[NSFileManager defaultManager] removeItemAtPath:twin error:NULL];
            }
            if ([[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
                removed++;
                if ([path isEqualToString:weakSelf.selectedPath ?: @""]) weakSelf.selectedPath = nil;
            }
        }
        [weakSelf appendLog:OPF(@"已删除 %lu 个文件", (unsigned long)removed)];
        [weakSelf.selection removeAllObjects];
        [weakSelf toggleSelecting];
        [weakSelf rescan];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)handleShareDebugNotification:(NSNotification *)note
{
    [self shareDebugLog];
}

- (void)handlePickFileNotification:(NSNotification *)note
{
    [self pickTapped];
}

- (void)pickTapped
{
    if (self.busy) return;
    self.pickerKind = 0;
    [self presentImportPicker];
}

- (void)presentImportPicker
{
    UIDocumentPickerViewController *picker = nil;
    #if __IPHONE_OS_VERSION_MAX_ALLOWED >= 140000
    if (@available(iOS 14.0, *)) {
        picker = [[UIDocumentPickerViewController alloc] initForOpeningContentTypes:@[UTTypeData]
                                                                            asCopy:YES];
    }
    #endif
    if (!picker) {
        /* iOS 12 / 13 以及用旧 SDK 编译时的回退 */
        picker = [[UIDocumentPickerViewController alloc] initWithDocumentTypes:@[@"public.data"]
                                                                       inMode:UIDocumentPickerModeImport];
    }
    picker.delegate = self;
    picker.allowsMultipleSelection = NO;
    [self presentViewController:picker animated:YES completion:nil];
}

- (void)shaderPackTapped
{
    if (self.busy) return;
    NSInteger mode = self.modeControl.selectedSegmentIndex;
    if (mode == 0) return;
    NSArray<NSString *> *storedPacks = [self shaderPackFilesInDocuments];
    BOOL hasCurrent = self.shaderPackPath.length > 0;
    if (!hasCurrent && storedPacks.count == 0) {
        self.pickerKind = 1;
        [self presentImportPicker];
        return;
    }

    __weak typeof(self) weakSelf = self;
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"光影包")
                                                               message:hasCurrent
                                                                    ? self.shaderPackPath.lastPathComponent : nil
                                                        preferredStyle:UIAlertControllerStyleActionSheet];
    [a addAction:[UIAlertAction actionWithTitle:(hasCurrent ? T(@"更换光影包") : T(@"选择光影包"))
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *action) {
        weakSelf.pickerKind = 1;
        [weakSelf presentImportPicker];
    }]];
    if (hasCurrent) {
        [a addAction:[UIAlertAction actionWithTitle:T(@"移除光影包") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
            NSMutableSet<NSString *> *paths = [NSMutableSet set];
            if (weakSelf.shaderPackPath.length) [paths addObject:weakSelf.shaderPackPath];
            if (weakSelf.shaderPackSourcePath.length) [paths addObject:weakSelf.shaderPackSourcePath];
            [weakSelf confirmDeleteShaderPackFiles:paths.allObjects title:T(@"移除光影包")];
        }]];
    }
    NSMutableSet<NSString *> *all = [NSMutableSet setWithArray:storedPacks];
    if (self.shaderPackPath.length) [all addObject:self.shaderPackPath];
    if (self.shaderPackSourcePath.length) [all addObject:self.shaderPackSourcePath];
    if (all.count > 0) {
        [a addAction:[UIAlertAction actionWithTitle:T(@"清理全部光影包") style:UIAlertActionStyleDestructive
                                            handler:^(UIAlertAction *action) {
            [weakSelf confirmDeleteShaderPackFiles:all.allObjects title:T(@"清理全部光影包")];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    if (a.popoverPresentationController) {
        a.popoverPresentationController.sourceView = self.shaderPackRow;
        a.popoverPresentationController.sourceRect = self.shaderPackRow.bounds;
        a.popoverPresentationController.permittedArrowDirections = UIPopoverArrowDirectionAny;
    }
    [self presentViewController:a animated:YES completion:nil];
}

- (void)documentPicker:(UIDocumentPickerViewController *)controller
didPickDocumentsAtURLs:(NSArray<NSURL *> *)urls
{
    NSURL *url = urls.firstObject;
    if (!url) return;
    if (self.pickerKind == 1) {
        [self importShaderPackFromURL:url];
        return;
    }

    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = OPDocumentsPath();
    if (!docs) return;

    NSString *name = url.lastPathComponent;
    if (name.length == 0) name = @"Minecraft.ipa";
    if (![name.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
        name = [name stringByAppendingPathExtension:@"ipa"];
    }
    NSString *dest = [docs stringByAppendingPathComponent:name];
    int n = 2;
    while ([fm fileExistsAtPath:dest]) {
        NSString *stem = [name stringByDeletingPathExtension];
        dest = [docs stringByAppendingPathComponent:
                OPF(@"%@_%d.ipa", stem, n++)];
    }

    /* “导入”模式下系统已把文件复制进 App 的临时目录；直接 move 成最终文件，
       少一次 700 MB–2 GB 的复制，也省一半临时空间。跨卷时才退回 copy。 */
    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *e = nil;
    NSURL *destURL = [NSURL fileURLWithPath:dest];
    BOOL ok = [fm moveItemAtURL:url toURL:destURL error:&e];
    if (!ok) {
        e = nil;
        ok = [fm copyItemAtURL:url toURL:destURL error:&e];
        if (ok) [fm removeItemAtURL:url error:NULL];
    }
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!ok) {
        [self presentError:OPF(@"复制失败：%@", e.localizedDescription ?: T(@"未知错误"))
                      title:T(@"导入失败")];
        return;
    }

    [self appendLog:OPF(@"已导入 %@", dest.lastPathComponent)];
    self.selectedPath = dest;
    [self rescan];
    self.selectedPath = dest;
    [self syncSelection];
    [self updateActionState];
}

- (void)importShaderPackFromURL:(NSURL *)url
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = OPDocumentsPath();
    if (!docs) return;
    NSString *name = url.lastPathComponent;
    NSString *ext = name.pathExtension.lowercaseString;
    if (![ext isEqualToString:@"mcpack"] && ![ext isEqualToString:@"zip"]) {
        [self presentError:T(@"光影包必须是 .mcpack 或 .zip 文件") title:T(@"导入失败")];
        return;
    }
    if (name.length == 0) name = @"shader.mcpack";
    NSString *dest = [docs stringByAppendingPathComponent:name];
    int n = 2;
    while ([fm fileExistsAtPath:dest]) {
        NSString *stem = [name stringByDeletingPathExtension];
        dest = [docs stringByAppendingPathComponent:
                OPF(@"%@_%d.%@", stem, n++, name.pathExtension)];
    }

    BOOL scoped = [url startAccessingSecurityScopedResource];
    NSError *e = nil;
    NSURL *destURL = [NSURL fileURLWithPath:dest];
    BOOL ok = [fm moveItemAtURL:url toURL:destURL error:&e];
    if (!ok) {
        e = nil;
        ok = [fm copyItemAtURL:url toURL:destURL error:&e];
        if (ok) [fm removeItemAtURL:url error:NULL];
    }
    if (scoped) [url stopAccessingSecurityScopedResource];
    if (!ok) {
        [self presentError:OPF(@"复制光影包失败：%@", e.localizedDescription ?: T(@"未知错误"))
                      title:T(@"导入失败")];
        return;
    }
    self.pickerKind = 0;
    NSString *nestedError = nil;
    NSArray<NSDictionary<NSString *, id> *> *nested =
        [OPShaderPackageValidator nestedPacksInWrapper:dest error:&nestedError];
    if (nested.count > 0) {
        self.pendingShaderPackImportPath = dest;
        [self promptForNestedShaderPacks:nested fromArchive:dest];
    } else {
        [self useShaderPackPath:dest source:nil];
    }
}

- (void)documentPickerWasCancelled:(UIDocumentPickerViewController *)controller
{
    self.pickerKind = 0;
}

- (NSArray<NSString *> *)shaderPackFilesInDocuments
{
    NSString *docs = OPDocumentsPath();
    NSArray<NSString *> *names =
        [[NSFileManager defaultManager] contentsOfDirectoryAtPath:docs error:NULL] ?: @[];
    NSMutableArray<NSString *> *out = [NSMutableArray array];
    for (NSString *name in names) {
        if ([name.lowercaseString hasSuffix:@".mcpack"]) {
            [out addObject:[docs stringByAppendingPathComponent:name]];
        }
    }
    return out;
}

- (NSUInteger)deleteShaderPackFiles:(NSArray<NSString *> *)paths
{
    NSFileManager *fm = [NSFileManager defaultManager];
    NSUInteger removed = 0;
    for (NSString *path in paths) {
        if (path.length == 0 || ![fm fileExistsAtPath:path]) continue;
        if ([fm removeItemAtPath:path error:NULL]) removed++;
    }
    return removed;
}

- (void)clearShaderPackSelection
{
    self.shaderPackPath = nil;
    self.shaderPackSourcePath = nil;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d removeObjectForKey:@"OPShaderPackPath"];
    [d removeObjectForKey:@"OPShaderPackSourcePath"];
    [self updateShaderPackRow];
}

- (void)confirmDeleteShaderPackFiles:(NSArray<NSString *> *)paths title:(NSString *)title
{
    if (paths.count == 0) return;
    NSString *msg = OPF(@"会删除 App 数据目录中保存的 %lu 个光影包文件，且不可恢复。",
                        (unsigned long)paths.count);
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:T(@"删除") style:UIAlertActionStyleDestructive
                                      handler:^(UIAlertAction *action) {
        NSUInteger removed = [weakSelf deleteShaderPackFiles:paths];
        [weakSelf appendLog:OPF(@"已删除 %lu 个文件", (unsigned long)removed)];
        [weakSelf clearShaderPackSelection];
    }]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)cancelPendingShaderPackImport
{
    NSString *path = self.pendingShaderPackImportPath;
    self.pendingShaderPackImportPath = nil;
    if (path.length) [self deleteShaderPackFiles:@[path]];
}

- (void)useShaderPackPath:(NSString *)path source:(NSString *)source
{
    NSMutableSet<NSString *> *old = [NSMutableSet set];
    if (self.shaderPackPath.length) [old addObject:self.shaderPackPath];
    if (self.shaderPackSourcePath.length) [old addObject:self.shaderPackSourcePath];
    if (path.length) [old removeObject:path];
    if (source.length) [old removeObject:source];
    if (old.count) [self deleteShaderPackFiles:old.allObjects];
    self.pendingShaderPackImportPath = nil;
    self.shaderPackPath = path;
    self.shaderPackSourcePath = source;
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    [d setObject:(path ?: @"") forKey:@"OPShaderPackPath"];
    if (source.length) [d setObject:source forKey:@"OPShaderPackSourcePath"];
    else [d removeObjectForKey:@"OPShaderPackSourcePath"];
    [self updateShaderPackRow];
    [self appendLog:OPF(@"已选择光影包：%@", path.lastPathComponent)];
}

- (NSString *)nestedShaderPackDestinationForOuter:(NSString *)outer entryName:(NSString *)entry
{
    NSString *outerStem = outer.lastPathComponent.stringByDeletingPathExtension;
    NSString *innerStem = entry.lastPathComponent.stringByDeletingPathExtension;
    NSString *base = [NSString stringWithFormat:@"%@ - %@", outerStem, innerStem];
    NSMutableCharacterSet *bad = [[NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"] mutableCopy];
    [bad formUnionWithCharacterSet:[NSCharacterSet controlCharacterSet]];
    base = [[base componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    if (base.length > 120) base = [base substringToIndex:120];
    if (base.length == 0) base = @"shader";
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = OPDocumentsPath();
    NSString *name = [base stringByAppendingString:@".mcpack"];
    NSString *dest = [docs stringByAppendingPathComponent:name];
    int n = 2;
    while ([fm fileExistsAtPath:dest]) {
        dest = [docs stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@_%d.mcpack", base, n++]];
    }
    return dest;
}

- (void)selectNestedShaderPackEntry:(NSString *)entry fromArchive:(NSString *)outer
{
    NSString *dest = [self nestedShaderPackDestinationForOuter:outer entryName:entry];
    NSString *err = nil;
    NSString *out = [OPShaderPackageValidator extractNestedPack:outer entry:entry
                                                         toPath:dest error:&err];
    if (!out) {
        self.pendingShaderPackImportPath = nil;
        [self presentError:err ?: T(@"未知错误") title:T(@"导入失败")];
        return;
    }
    [self useShaderPackPath:out source:outer];
}

- (void)promptForNestedShaderPacks:(NSArray<NSDictionary<NSString *, id> *> *)all
                       fromArchive:(NSString *)outer
{
    NSMutableArray<NSDictionary<NSString *, id> *> *ios = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *candidate in all) {
        NSString *name = candidate[@"name"];
        if ([name localizedCaseInsensitiveContainsString:@"ios"] ||
            [name localizedCaseInsensitiveContainsString:@"hynis"]) {
            [ios addObject:candidate];
        }
    }
    NSArray<NSDictionary<NSString *, id> *> *choices = ios.count ? ios : all;
    if (choices.count == 0) return;
    if (choices.count == 1) {
        [self selectNestedShaderPackEntry:choices[0][@"name"] fromArchive:outer];
        return;
    }
    NSString *message = T(@"这个文件包含多个光影包，请选择要使用的版本。");
    __weak typeof(self) weakSelf = self;
    if (!OPUseNewDialogs()) {
        UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"光影包")
                                                                  message:message
                                                           preferredStyle:UIAlertControllerStyleAlert];
        for (NSDictionary<NSString *, id> *candidate in choices) {
            NSString *entry = candidate[@"name"];
            [a addAction:[UIAlertAction actionWithTitle:entry style:UIAlertActionStyleDefault
                                                handler:^(UIAlertAction *action) {
                [weakSelf selectNestedShaderPackEntry:entry fromArchive:outer];
            }]];
        }
        [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel
                                        handler:^(UIAlertAction *action) {
            [weakSelf cancelPendingShaderPackImport];
        }]];
        [self presentViewController:a animated:YES completion:nil];
        return;
    }
    OPChoiceSheet *sheet = [[OPChoiceSheet alloc] init];
    sheet.sheetTitle = T(@"光影包");
    sheet.sheetMessage = message;
    NSMutableArray<OPChoiceItem *> *items = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *candidate in choices) {
        NSString *entry = candidate[@"name"];
        OPChoiceItem *item = [[OPChoiceItem alloc] init];
        item.title = entry;
        item.action = ^{ [weakSelf selectNestedShaderPackEntry:entry fromArchive:outer]; };
        [items addObject:item];
    }
    sheet.items = items;
    sheet.onCancel = ^{ [weakSelf cancelPendingShaderPackImport]; };
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    if (@available(iOS 13.0, *)) sheet.modalInPresentation = YES;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)startTapped
{
    if (self.busy || self.selecting || self.selectedPath.length == 0) return;
    for (OPFileRow *r in self.rows) [r closeSwipeAnimated:NO];
    self.busy = YES;
    OPCancelReset();
    self.cancelItem.enabled = YES;
    self.progress.hidden = NO;
    self.progress.progress = 0.0;
    [self.logText setString:@""];
    self.logView.text = @"";
    [self updateActionState];
    if (!self.logExpanded) { self.logExpanded = YES; [self applyLogStateAnimated:YES]; }
    [self appendLog:T(@"开始处理…")];
    [self beginProgressTrackingWithContext:OPF(@"正在处理：%@", self.selectedPath.lastPathComponent)
                              announcement:T(@"开始处理…")];
    NSInteger mode = self.modeControl.selectedSegmentIndex;
    NSString *src = self.selectedPath;
    NSString *packPath = (mode == 0) ? nil : self.shaderPackPath;
    BOOL shaderMode = (mode == OPShaderModeIndex);
    NSArray<NSString *> *dylibs;
    if (shaderMode) dylibs = OPHynisLoaderPaths();
    else if (mode == OPInjectModeIndex) dylibs = OPDylibPaths();
    else dylibs = @[];
    NSString *bundleID = self.customBundleID;
    NSInteger compressionLevel = [self currentCompressionLevel];
    OPDebugUI(@"开始单文件处理 %@ · 模式=%ld · 包名=%@ · 注入 dylib=%lu · 光影包=%@",
              src.lastPathComponent, (long)mode,
              bundleID ?: @"(原包名)", (unsigned long)dylibs.count,
              packPath ?: @"(无)");
    __weak typeof(self) weakUI = self;
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.3 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        UIView *bar = weakUI.progress;
        OPDebugUI(@"进度条布局：frame=%@ hidden=%d alpha=%.2f 父=%@ 祖父=%@",
                  NSStringFromCGRect(bar.frame), bar.hidden, bar.alpha,
                  NSStringFromClass(bar.superview.class),
                  NSStringFromClass(bar.superview.superview.class));
    });

    /* 参数在点击的瞬间定死：处理中再改界面也不会影响这次产物 */
    __weak typeof(self) weakSelf = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        BOOL cancelled = NO;
        OPShaderTarget *target = nil;
        OPShaderPackReport *packReport = nil;
        OPShaderExportResult *packOut = nil;
        NSString *packError = nil;

        if ((shaderMode || packPath.length) && OPHynisLoaderPaths().count == 0) {
            err = T(@"App 内没有找到 libhynisloader.dylib，无法注入光影");
        }

        if (!err && (shaderMode || packPath.length)) {
            [weakSelf engineProgress:0.0f status:T(@"校验光影包…")];
            [weakSelf engineLog:OPF(@"正在读取目标版本：%@", src.lastPathComponent)];
            target = [OPVersionResolver resolveIPA:src error:&err];
            if (target) {
                [weakSelf engineLog:OPF(@"目标：%@ · material v%llu",
                                        target.shortVersion, (unsigned long long)target.materialVersion)];
                if (packPath.length) {
                    packReport = [OPShaderPackageValidator
                        validatePack:packPath
                        targetMaterialVersion:target.materialVersion
                        targetFormatIteration:target.materialFormatIteration
                                               error:&err];
                    if (packReport) {
                        if (packReport.ok) {
                            [weakSelf engineLog:OPF(@"光影包校验通过：%@", packReport.summary)];
                            for (NSString *w in packReport.warnings) [weakSelf engineLog:OPF(@"⚠︎ %@", w)];
                        } else {
                            err = packReport.failureMessage.length
                                ? packReport.failureMessage
                                : T(@"光影包校验失败");
                        }
                    }
                }
            }
            if (OPCancelRequested()) cancelled = YES;
        }

        NSString *out = nil;
        if (!err) {
            OPEngine *eng = [[OPEngine alloc] init];
            eng.delegate = weakSelf;
            eng.compressionLevel = (int)compressionLevel;
            eng.pendingShaderExport = packPath.length > 0;
            if (shaderMode) {
                out = [eng patchIPA:src dylibs:dylibs bundleID:bundleID
                        removeOreUI:NO error:&err];
            } else {
                out = [eng patchIPA:src dylibs:dylibs bundleID:bundleID error:&err];
            }
            cancelled = eng.cancelled || (out && packPath.length && OPCancelRequested());
        }

        if (out && packPath.length && target && !cancelled) {
            packOut = [OPShaderPackageValidator exportPack:packPath
                                              toDirectory:OPDocumentsPath()
                                            targetVersion:target.shortVersion
                                    targetMaterialVersion:target.materialVersion
                                  targetFormatIteration:target.materialFormatIteration
                                              cancelled:OPCancelRequested
                                           wasCancelled:&cancelled
                                                    error:&packError];
            if (packOut) [weakSelf engineProgress:1.0f status:T(@"完成")];
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            NSInteger finalMode = mode;
            self.busy = NO;
            [self stopProgressTracking];
            NSString *status;
            if (cancelled) {
                status = out ? T(@"已取消光影导出，已保留 IPA") : T(@"已取消");
                [self appendLog:status];
            } else if (out && packPath.length && !packOut) {
                status = T(@"部分成功：已保留 IPA，光影包导出失败");
                [self appendLog:status];
                [self appendLog:OPF(@"✗ 光影包导出失败：%@", T(packError ?: @"未知错误"))];
            } else if (out) {
                status = packOut ? OPF(@"完成：%@ + 光影包", out.lastPathComponent)
                                 : OPF(@"完成：%@", out.lastPathComponent);
                [self appendLog:T(@"处理完成 ✓")];
                if (packOut) {
                    if (packOut.convertedMaterialCount > 0) {
                        [self appendLog:OPF(@"光影包：%@（已转换 %lu 个 material 到 v%llu.%d）",
                                            packOut.path.lastPathComponent,
                                            (unsigned long)packOut.convertedMaterialCount,
                                            (unsigned long long)target.materialVersion,
                                            target.materialFormatIteration)];
                    } else {
                        [self appendLog:OPF(@"光影包：%@（格式已匹配，原样导出）", packOut.path.lastPathComponent)];
                    }
                }
                OPDebugUI(@"单文件完成 mode=%ld shaderPack=%@", (long)finalMode,
                          packOut ? packOut.path : @"(none)");
            } else {
                OPDebugErr(@"单文件失败：%@", err ?: @"未知错误");
                status = T(@"失败");
                [self appendLog:OPF(@"✗ %@", err ?: @"未知错误")];
                [self presentError:err ?: @"未知错误"];
            }
            [self updateActionState];
            [self rescanQuiet];
            self.statusLabel.text = status;
            if (cancelled || out) [self announce:self.statusLabel.text];
        });
    });
}

static NSArray<NSDictionary<NSString *, id> *> *OPShaderDetectSections(
    NSDictionary *res, OPShaderTarget *target, NSString *packPath,
    OPShaderPackReport *packReport, NSString *packError, BOOL loaderOK)
{
    NSMutableArray<NSDictionary<NSString *, id> *> *sections = [NSMutableArray array];
    NSMutableArray<NSString *> *info = [NSMutableArray array];

    NSString *bundle = [res[@"bundleId"] isKindOfClass:[NSString class]] ? res[@"bundleId"] : nil;
    if (bundle.length) [info addObject:OPF(@"应用：%@", bundle)];
    NSString *method = [res[@"method"] isKindOfClass:[NSString class]] ? res[@"method"] : nil;
    NSString *why = [res[@"why"] isKindOfClass:[NSString class]] ? res[@"why"] : nil;
    id offsetValue = res[@"offset"];
    id scoreValue = res[@"score"];
    if (method.length) {
        [info addObject:OPF(@"定位方式：%s", method.UTF8String)];
        unsigned long long offset = [offsetValue respondsToSelector:@selector(unsignedLongLongValue)]
            ? [offsetValue unsignedLongLongValue] : 0;
        int score = [scoreValue respondsToSelector:@selector(intValue)]
            ? [scoreValue intValue] : 0;
        [info addObject:OPF(@"函数偏移：0x%08llX  score=%d", offset, score)];
        if (why.length) [info addObject:OPF(@"特征：%s", why.UTF8String)];
    }
    if (target) {
        [info addObject:OPF(@"目标：%@ · material v%llu",
                            target.shortVersion ?: @"?",
                            (unsigned long long)target.materialVersion)];
        [info addObject:T(@"RenderDragon：是")];
    }
    [info addObject:loaderOK ? T(@"HynisLoader：已内置") : T(@"HynisLoader：未找到")];
    [sections addObject:@{@"title": T(@"检测信息"), @"lines": info}];

    NSMutableArray<NSString *> *packLines = [NSMutableArray array];
    if (packPath.length) {
        [packLines addObject:OPF(@"文件：%@", packPath.lastPathComponent)];
        if (packReport) {
            if (packReport.summary.length) [packLines addObject:packReport.summary];
            for (NSString *w in packReport.warnings) [packLines addObject:OPF(@"⚠︎ %@", w)];
            if (!packReport.ok && packReport.failureMessage.length) {
                [packLines addObject:packReport.failureMessage];
            }
        } else if (packError.length) {
            [packLines addObject:packError];
        }
    } else {
        [packLines addObject:T(@"未选择（可选）")];
        [packLines addObject:T(@"未选择光影包，将只注入 HynisLoader")];
    }
    [sections addObject:@{@"title": T(@"光影包"), @"lines": packLines}];
    return sections;
}

- (void)detectTapped
{
    if (self.busy || self.selecting || self.selectedPath.length == 0) return;
    for (OPFileRow *r in self.rows) [r closeSwipeAnimated:NO];
    self.busy = YES;
    OPCancelReset();
    self.cancelItem.enabled = YES;
    self.progress.hidden = NO;
    self.progress.progress = 0.0;
    self.progress.accessibilityValue = @"0%";
    [self.logText setString:@""];
    self.logView.text = @"";
    [self updateActionState];
    if (!self.logExpanded) { self.logExpanded = YES; [self applyLogStateAnimated:YES]; }
    [self appendLog:T(@"开始检测…")];
    [self beginProgressTrackingWithContext:OPF(@"正在检测：%@", self.selectedPath.lastPathComponent)
                              announcement:T(@"开始检测…")];

    NSInteger mode = self.modeControl.selectedSegmentIndex;
    NSString *src = self.selectedPath;
    NSString *packPath = (mode == 0) ? nil : self.shaderPackPath;
    BOOL shaderMode = (mode == OPShaderModeIndex);
    BOOL custom = shaderMode || (mode == OPInjectModeIndex && packPath.length > 0);
    __weak typeof(self) weakUI = self;
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
        NSString *err = nil;
        NSString *targetErr = nil;
        NSString *packErr = nil;
        NSString *fatalErr = nil;
        BOOL cancelled = NO;
        NSDictionary *res = nil;
        OPShaderTarget *target = nil;
        OPShaderPackReport *packReport = nil;
        BOOL loaderOK = OPHynisLoaderPaths().count > 0;

        if (!custom) {
            OPEngine *eng = [[OPEngine alloc] init];
            eng.delegate = weakUI;
            res = [eng inspectIPA:src error:&err];
            cancelled = eng.cancelled;
        } else {
            if (mode == OPInjectModeIndex) {
                OPEngine *eng = [[OPEngine alloc] init];
                eng.delegate = weakUI;
                res = [eng inspectIPA:src error:&err];
                cancelled = eng.cancelled;
                if (!res && !cancelled) fatalErr = err ?: T(@"检测失败");
            }
            if (!cancelled && !fatalErr) {
                target = [OPVersionResolver resolveIPA:src error:&targetErr];
                if (target && packPath.length) {
                    packReport = [OPShaderPackageValidator
                        validatePack:packPath targetMaterialVersion:target.materialVersion
                        targetFormatIteration:target.materialFormatIteration
                                 error:&packErr];
                }
            }
            if (shaderMode && !target && !cancelled) {
                fatalErr = targetErr ?: T(@"无法识别目标 IPA 的 RenderDragon 版本");
            }
            if (OPCancelRequested()) cancelled = YES;
            if (!res && target) {
                res = @{@"version": target.shortVersion ?: @"?",
                        @"build": target.buildVersion ?: @"?",
                        @"bundleId": target.bundleID ?: @"?"};
            }
        }

        dispatch_async(dispatch_get_main_queue(), ^{
            __strong typeof(weakUI) strongUI = weakUI;
            if (!strongUI) return;
            strongUI.busy = NO;
            [strongUI stopProgressTracking];
            strongUI.progress.hidden = YES;
            strongUI.progress.progress = 0.0;
            strongUI.progress.accessibilityValue = @"0%";
            NSString *finalStatus = T(@"检测失败");
            OPDetectSheet *sheet = nil;

            if (cancelled) {
                finalStatus = T(@"已取消");
                [strongUI appendLog:T(@"已取消")];
            } else if (fatalErr) {
                [strongUI appendLog:OPF(@"✗ %@", fatalErr)];
                [strongUI presentError:fatalErr title:T(@"检测失败")];
            } else if (custom) {
                BOOL oreuiPatched = res && [res[@"patched"] boolValue];
                BOOL targetOK = target != nil;
                BOOL packOK = (packPath.length == 0) || (packReport && packReport.ok);
                BOOL oreuiOK = (mode != OPInjectModeIndex) || !oreuiPatched;
                BOOL canProcess = targetOK && loaderOK && packOK && oreuiOK;
                BOOL already = (!oreuiOK && targetOK && loaderOK && packOK);
                NSString *statusText = canProcess ? T(@"可以处理")
                    : (already ? T(@"已经处理过") : T(@"无法处理"));
                NSString *detail = nil;
                if (!targetOK) {
                    detail = targetErr ?: T(@"无法识别目标版本");
                } else if (!loaderOK) {
                    detail = T(@"App 内没有找到 libhynisloader.dylib，无法注入光影");
                } else if (!packOK) {
                    detail = packErr ?: (packReport.failureMessage.length
                        ? packReport.failureMessage : T(@"光影包校验失败"));
                } else if (!oreuiOK) {
                    detail = T(@"这个 IPA 已经去过 OreUI 了，无需重复处理");
                } else if (shaderMode && packPath.length == 0) {
                    detail = T(@"未选择光影包，将只注入 HynisLoader");
                }
                if (canProcess || already) {
                    [strongUI appendLog:statusText];
                } else {
                    [strongUI appendLog:OPF(@"✗ %@", detail ?: statusText)];
                }
                finalStatus = T(@"检测完成");
                sheet = [[OPDetectSheet alloc] init];
                sheet.result = res ?: @{@"version": @"?", @"build": @"?"};
                sheet.patched = oreuiPatched;
                sheet.customLayout = YES;
                sheet.customStatus = statusText;
                sheet.customStatusDetail = detail;
                sheet.canProcess = canProcess;
                sheet.customSections = OPShaderDetectSections(
                    res, target, packPath, packReport, packErr, loaderOK);
                sheet.modalPresentationStyle = UIModalPresentationFormSheet;
                if (@available(iOS 13.0, *)) sheet.modalInPresentation = NO;
                __weak typeof(strongUI) weakVC = strongUI;
                sheet.onProcess = ^{ [weakVC startTapped]; };
            } else if (res) {
                BOOL patched = [res[@"patched"] boolValue];
                finalStatus = T(@"检测完成");
                [strongUI appendLog:patched ? T(@"已经处理过") : T(@"可以处理")];
                sheet = [[OPDetectSheet alloc] init];
                sheet.result = res;
                sheet.patched = patched;
                sheet.modalPresentationStyle = UIModalPresentationFormSheet;
                if (@available(iOS 13.0, *)) sheet.modalInPresentation = NO;
                __weak typeof(strongUI) weakVC = strongUI;
                sheet.onProcess = ^{ [weakVC startTapped]; };
            } else {
                [strongUI appendLog:OPF(@"✗ %@", err ?: T(@"未知错误"))];
                [strongUI presentError:err ?: T(@"未知错误") title:T(@"检测失败")];
            }

            [strongUI updateActionState];
            strongUI.statusLabel.text = finalStatus;
            if (cancelled || res || fatalErr) [strongUI announce:finalStatus];
            if (sheet) [strongUI presentViewController:sheet animated:YES completion:nil];
        });
    });
}

- (void)rescanQuiet
{
    BOOL busy = self.busy;
    self.busy = NO;
    NSString *keep = self.selectedPath;
    [self rescan];
    self.busy = busy;
    if (self.pendingImport) { keep = self.pendingImport; self.pendingImport = nil; }
    if (keep) { self.selectedPath = keep; [self syncSelection]; }
}

- (void)sharePath:(NSString *)path fromRow:(OPFileRow *)row
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    OPDebugUI(@"分享 %@", path.lastPathComponent);
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                    applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = row ?: self.view;
        vc.popoverPresentationController.sourceRect = row ? row.bounds
            : CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)presentError:(NSString *)msg
{
    [self presentError:msg title:T(@"处理失败")];
}

- (void)presentError:(NSString *)msg title:(NSString *)title
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:title ?: T(@"处理失败")
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    if ([[NSFileManager defaultManager] fileExistsAtPath:OPDebugPath()]) {
        [a addAction:[UIAlertAction actionWithTitle:T(@"分享日志")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) {
            [self shareDebugLog];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:T(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (OPConfirmSheet *)clearLogSheet
{
    NSString *path = OPDebugPath();
    NSError *attrsErr = nil;
    unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:&attrsErr][NSFileSize] unsignedLongLongValue];

    OPConfirmSheet *sheet = [[OPConfirmSheet alloc] init];
    sheet.sheetTitle = T(@"清理日志");
    sheet.sheetMessage = OPF(T(@"会删除 OreUI-Debug.log（%.1f KB），不可恢复。"), size / 1024.0);
    sheet.confirmTitle = T(@"清理");
    sheet.cancelTitle = T(@"取消");
    sheet.sheetSymbolName = @"trash.fill";
    sheet.destructive = YES;
    __weak typeof(self) weakSelf = self;
    sheet.confirmAction = ^{
        NSError *err = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
            [weakSelf presentError:OPF(T(@"清理失败：%@"), err.localizedDescription ?: T(@"未知错误"))
                              title:T(@"清理失败")];
            return;
        }
        weakSelf.debugShareButton.hidden = YES;
        weakSelf.debugClearButton.hidden = YES;
        NSString *done = T(@"调试日志已清理");
        [weakSelf appendLog:done];
        [weakSelf announce:done];
    };
    return sheet;
}

- (void)presentLegacyClearAlert
{
    NSString *path = OPDebugPath();
    NSError *attrsErr = nil;
    unsigned long long size = [[[NSFileManager defaultManager] attributesOfItemAtPath:path error:&attrsErr][NSFileSize] unsignedLongLongValue];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"清理日志")
                                                              message:OPF(T(@"会删除 OreUI-Debug.log（%.1f KB），不可恢复。"), size / 1024.0)
                                                       preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:T(@"清理") style:UIAlertActionStyleDestructive
                                        handler:^(UIAlertAction *x) {
        NSError *err = nil;
        if (![[NSFileManager defaultManager] removeItemAtPath:path error:&err]) {
            [weakSelf presentError:OPF(T(@"清理失败：%@"), err.localizedDescription ?: T(@"未知错误"))
                              title:T(@"清理失败")];
            return;
        }
        weakSelf.debugShareButton.hidden = YES;
        weakSelf.debugClearButton.hidden = YES;
        NSString *done = T(@"调试日志已清理");
        [weakSelf appendLog:done];
        [weakSelf announce:done];
    }]];
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    if (a.popoverPresentationController) {
        a.popoverPresentationController.sourceView = self.debugClearButton;
        a.popoverPresentationController.sourceRect = self.debugClearButton.bounds;
    }
    [self presentViewController:a animated:YES completion:nil];
}

- (void)clearDebugTapped
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:OPDebugPath()]) return;
    if (!OPUseNewDialogs()) {
        [self presentLegacyClearAlert];
        return;
    }
    OPConfirmSheet *sheet = [self clearLogSheet];
    sheet.modalPresentationStyle = UIModalPresentationOverFullScreen;
    sheet.modalTransitionStyle = UIModalTransitionStyleCrossDissolve;
    if (@available(iOS 13.0, *)) sheet.modalInPresentation = YES;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)shareDebugLog
{
    NSString *path = OPDebugPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[[NSURL fileURLWithPath:path]]
                                                                     applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.debugShareButton ?: self.view;
        vc.popoverPresentationController.sourceRect = self.debugShareButton ? self.debugShareButton.bounds : self.view.bounds;
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (UIView *)buildSettingsCard
{
    UILabel *head = OPHeader(@"slider.horizontal.3", @"3 · 设置");
    self.settingsHeadLabel = head;

    UILabel *title = OPLabel(T(@"新 UI 风格"),
                             OPFont(UIFontTextStyleBody, UIFontWeightRegular), OPLabelColor());
    [title setContentHuggingPriority:UILayoutPriorityDefaultLow
                             forAxis:UILayoutConstraintAxisHorizontal];

    self.modernUISwitch = [[UISwitch alloc] init];
    self.modernUISwitch.on = OPModernUIEnabled();
    self.modernUISwitch.accessibilityLabel = T(@"新 UI 风格");
    self.modernUISwitch.accessibilityHint = T(@"关闭后立即恢复旧版样式，选择会被记住");
    [self.modernUISwitch addTarget:self action:@selector(modernUIToggled)
                  forControlEvents:UIControlEventValueChanged];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.modernUISwitch]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 16.0;

    UILabel *hint = OPLabel(@"关闭后立即恢复旧版样式，选择会被记住。",
                            OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular),
                            OPSecondaryLabelColor());

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:@[head, row, hint]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 16.0;
    [box setCustomSpacing:8.0 afterView:head];
    return OPCard(box);
}

- (void)modernUIToggled
{
    if (!OPSupportsNewUIStyle() || !self.modernUISwitch) return;
    if (self.busy) {
        self.modernUISwitch.on = OPModernUIEnabled();
        return;
    }
    [[NSUserDefaults standardUserDefaults] setBool:self.modernUISwitch.on
                                             forKey:kOPModernUIStyleKey];
    [[NSUserDefaults standardUserDefaults] synchronize];
    OPDebugUI(@"界面风格 → %@", self.modernUISwitch.on ? @"新 UI" : @"经典");
    [self rebuildInterfacePreservingSelection];
}

- (UIView *)buildDebugCard
{
    UILabel *head = OPHeader(@"ladybug.fill", @"4 · 调试");
    self.debugHeadLabel = head;

    UILabel *title = OPLabel(@"记录调试日志", OPFont(UIFontTextStyleBody, UIFontWeightRegular), OPLabelColor());
    [title setContentHuggingPriority:UILayoutPriorityDefaultLow forAxis:UILayoutConstraintAxisHorizontal];

    self.debugSwitch = [[UISwitch alloc] init];
    self.debugSwitch.on = [[NSUserDefaults standardUserDefaults] boolForKey:@"OPDebugEnabled"];
    self.debugSwitch.accessibilityLabel = T(@"记录调试日志");
    self.debugSwitch.accessibilityHint = T(@"开启后把日志写入 App 内部的 OreUI-Debug.log");
    [self.debugSwitch addTarget:self action:@selector(debugToggled) forControlEvents:UIControlEventValueChanged];

    UIStackView *row = [[UIStackView alloc] initWithArrangedSubviews:@[title, self.debugSwitch]];
    row.axis = UILayoutConstraintAxisHorizontal;
    row.alignment = UIStackViewAlignmentCenter;
    row.spacing = 16.0;

    UILabel *hint = OPLabel(@"开启后会把日志写进 App 内部的 OreUI-Debug.log；出问题时点下面「分享日志」发出来。",
                            OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPSecondaryLabelColor());

    self.debugShareButton = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    self.debugShareButton.titleLabel.text = T(@"分享日志");
    [self.debugShareButton addTarget:self action:@selector(shareDebugTapped)
                    forControlEvents:UIControlEventTouchUpInside];
    self.debugShareButton.hidden = ![[NSFileManager defaultManager] fileExistsAtPath:OPDebugPath()];

    self.debugClearButton = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    self.debugClearButton.titleLabel.text = T(@"清理日志");
    [self.debugClearButton addTarget:self action:@selector(clearDebugTapped)
                     forControlEvents:UIControlEventTouchUpInside];
    self.debugClearButton.hidden = self.debugShareButton.hidden;

    UILabel *version = OPLabel([NSString stringWithFormat:@"%@ %@", T(@"版本"),
                                OPAppVersionDisplayString()],
                               OPFont(UIFontTextStyleFootnote, UIFontWeightRegular),
                               OPSecondaryLabelColor());

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[head, row, hint, self.debugShareButton, self.debugClearButton, version]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 16.0;
    [box setCustomSpacing:8.0 afterView:head];
    [box setCustomSpacing:8.0 afterView:hint];
    [box setCustomSpacing:8.0 afterView:self.debugClearButton];
    return OPCard(box);
}

- (void)debugToggled
{
    OPDebugSetEnabled(self.debugSwitch.isOn);
    BOOL hasLog = [[NSFileManager defaultManager] fileExistsAtPath:OPDebugPath()];
    self.debugShareButton.hidden = !hasLog;
    self.debugClearButton.hidden = !hasLog;
    NSString *message = self.debugSwitch.isOn ? T(@"调试已开启") : T(@"调试已关闭");
    [self appendLog:message];
    [self announce:message];
}

- (void)shareDebugTapped
{
    NSString *path = OPDebugPath();
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    UIActivityViewController *vc = [[UIActivityViewController alloc]
        initWithActivityItems:@[[NSURL fileURLWithPath:path]] applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.debugShareButton;
        vc.popoverPresentationController.sourceRect = self.debugShareButton.bounds;
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (UIView *)hairline
{
    UIView *v = [[UIView alloc] init];
    v.translatesAutoresizingMaskIntoConstraints = NO;
    v.backgroundColor = OPSeparatorColor();
    [v.heightAnchor constraintEqualToConstant:0.5].active = YES;
    return v;
}

- (UIView *)creditsInfoRow:(NSString *)title value:(NSString *)value
{
    UILabel *t = OPLabel(title, OPFont(UIFontTextStyleSubheadline, UIFontWeightSemibold),
                         OPSecondaryLabelColor());
    UILabel *v = OPLabel(value, OPFont(UIFontTextStyleSubheadline, UIFontWeightRegular), OPLabelColor());
    UIStackView *h = [[UIStackView alloc] initWithArrangedSubviews:@[t, v]];
    h.axis = UILayoutConstraintAxisHorizontal;
    h.alignment = UIStackViewAlignmentTop;
    h.spacing = 16.0;
    [t.widthAnchor constraintEqualToAnchor:h.widthAnchor multiplier:0.40].active = YES;
    return h;
}

- (OPLinkRow *)creditsRow:(NSString *)title url:(NSString *)url action:(SEL)action
{
    OPLinkRow *row = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    row.titleLabel.text = T(title);
    row.accessibilityIdentifier = url;
    [row addTarget:self action:action forControlEvents:UIControlEventTouchUpInside];
    return row;
}

- (void)openCreditsLink:(OPLinkRow *)sender
{
    NSString *url = sender.accessibilityIdentifier;
    if (url.length == 0) return;
    OPDebugUI(@"打开链接 %@", url);
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:url] options:@{} completionHandler:nil];
}

- (void)copyGroupNumber
{
    UIPasteboard.generalPasteboard.string = OP_GROUP_NUMBER;
    OPDebugUI(@"已复制交流群号");
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"已复制群号 1125588087")
                                                              message:T(@"没检测到 QQ，群号已复制")
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:T(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}


- (void)showShareImportHelp
{
    OPShareImportSheet *sheet = [[OPShareImportSheet alloc] init];
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)openRepo
{
    OPDebugUI(@"打开仓库 %@", OP_REPO_URL);
    [[UIApplication sharedApplication] openURL:[NSURL URLWithString:OP_REPO_URL]
                                       options:@{}
                             completionHandler:nil];
}

- (void)checkForUpdates
{
    if (gOPCLI) return;
    NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:OP_LATEST_API]];
    [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
    req.timeoutInterval = 15.0;
    __weak typeof(self) weakSelf = self;
    [[[NSURLSession sharedSession] dataTaskWithRequest:req
                                    completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
        if (err || !data) {
            OPDebugUI(@"更新检查失败：%@", err.localizedDescription ?: @"无数据");
            return;
        }
        NSDictionary *json = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
        NSString *tag = nil;
        NSString *body = @"";
        NSString *download = nil;
        NSString *digest = nil;
        if (!OPParseLatestRelease(json, &tag, &body, &download, &digest)) {
            OPDebugUI(@"更新检查返回的内容不完整");
            return;
        }
        OPDebugUI(@"远端最新 %@", tag);
        dispatch_async(dispatch_get_main_queue(), ^{
            [weakSelf presentUpdateForVersion:tag body:body download:download digest:digest];
        });
    }] resume];
}

- (void)presentUpdateForVersion:(NSString *)tag body:(NSString *)body download:(NSString *)download
                          digest:(NSString *)digest
{
    if (!tag.length) return;
    NSString *current = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"0";
    if (!OPVersionIsNewer(tag, current)) {
        OPDebugUI(@"已是最新：%@（远端 %@）", current, tag);
        return;
    }
    NSString *skipped = [[NSUserDefaults standardUserDefaults] stringForKey:@"OPSkipVersion"];
    if (skipped.length && [skipped isEqualToString:tag]) {
        OPDebugUI(@"用户选择不再提醒 %@", tag);
        return;
    }
    if (self.presentedViewController || self.busy) return;

    NSString *shown = [tag hasPrefix:@"v"] || [tag hasPrefix:@"V"] ? [tag substringFromIndex:1] : tag;
    OPUpdateSheet *sheet = [[OPUpdateSheet alloc] init];
    sheet.versionText = shown;
    sheet.notes = OPPlainReleaseNotes(body);
    if (download.length == 0) {
        /* No IPA asset: "Update" falls back to the release page, so do not
           promise an in-app download or a TrollStore hand-off. */
        sheet.installHint = T(@"没有可自动下载的更新包，或更新包未通过安全校验；请前往发布页手动下载。");
    } else if (OPInstalledThroughTrollStore()) {
        sheet.installHint = [@[T(@"检测到巨魔：下载完成后会自动调用巨魔安装。"),
                               T(@"如果打开了「放大器」，请在巨魔设置里开启 URL Scheme。")]
                             componentsJoinedByString:@"\n"];
    } else {
        sheet.installHint = T(@"未检测到巨魔：下载完成后请选择签名软件打开更新包。");
    }
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    if (@available(iOS 13.0, *)) sheet.modalInPresentation = NO;

    __weak typeof(self) weakSelf = self;
    sheet.onUpdate = ^{
        if (download.length) {
            [weakSelf startUpdateDownload:download version:shown digest:digest];
        } else {
            NSString *url = [OP_REPO_URL stringByAppendingString:@"/releases/latest"];
            OPDebugUI(@"打开发布页 %@", url);
            [[UIApplication sharedApplication] openURL:[NSURL URLWithString:url]
                                               options:@{}
                                     completionHandler:nil];
        }
    };
    sheet.onSkip = ^{
        [[NSUserDefaults standardUserDefaults] setObject:tag forKey:@"OPSkipVersion"];
        OPDebugUI(@"不再提醒 %@", tag);
    };
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)startUpdateDownload:(NSString *)urlString version:(NSString *)version digest:(NSString *)digest
{
    if (urlString.length == 0 || self.busy) return;
    if (!OPIsTrustedUpdateURL(urlString)) {
        NSString *msg = T(@"下载地址无效");
        [self appendLog:OPF(@"✗ %@", msg)];
        [self presentError:msg title:T(@"下载失败")];
        return;
    }
    if (OPNormalizeSHA256(digest).length == 0) {
        NSString *msg = T(@"更新包 SHA-256 校验失败（文件可能不完整或来源不正确）");
        [self appendLog:OPF(@"✗ %@", msg)];
        [self presentError:msg title:T(@"更新包校验失败")];
        return;
    }
    NSString *name = [urlString lastPathComponent];
    if (name.length == 0 || ![name.lowercaseString hasSuffix:@".ipa"]) {
        name = [NSString stringWithFormat:@"OreUI-Patcher-%@.ipa", OPSafeFilenameComponent(version)];
    }
    NSString *dir = [OPDocumentsPath() stringByAppendingPathComponent:@"Updates"];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir
                              withIntermediateDirectories:YES
                                               attributes:nil
                                                    error:NULL];
    NSString *dest = [dir stringByAppendingPathComponent:name];
    OPDownloadSheet *sheet = [[OPDownloadSheet alloc] init];
    sheet.urlString = urlString;
    sheet.fileName = name;
    sheet.destinationPath = dest;
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    if (@available(iOS 13.0, *)) sheet.modalInPresentation = YES;
    __weak typeof(self) weakSelf = self;
    sheet.onFinished = ^(NSString *path, NSError *error) {
        [weakSelf downloadedUpdate:path error:error version:version digest:digest];
    };
    sheet.onCancel = ^{
        OPDebugUI(@"更新下载已取消");
    };
    OPDebugUI(@"开始应用内下载 %@", urlString);
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)downloadedUpdate:(NSString *)path error:(NSError *)error version:(NSString *)version
                  digest:(NSString *)digest
{
    if (error || path.length == 0) {
        if (error.code == NSURLErrorCancelled) return;
        if (path.length > 0) {
            [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
            [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingString:@".version"] error:NULL];
        }
        NSString *msg = error.localizedDescription ?: T(@"下载失败");
        [self appendLog:OPF(@"✗ %@", msg)];
        [self presentError:msg title:T(@"下载失败")];
        return;
    }
    NSString *verifyError = OPValidateUpdateIPA(path, version, digest);
    if (verifyError.length) {
        [[NSFileManager defaultManager] removeItemAtPath:path error:NULL];
        [[NSFileManager defaultManager] removeItemAtPath:[path stringByAppendingString:@".version"] error:NULL];
        [self appendLog:OPF(@"✗ %@", verifyError)];
        [self presentError:verifyError title:T(@"更新包校验失败")];
        return;
    }
    /* Mark which version this package installs. The newly installed version
       removes it on first launch once the running version catches up. */
    if (version.length > 0) {
        NSString *sidecar = [path stringByAppendingString:@".version"];
        [version writeToFile:sidecar atomically:YES encoding:NSUTF8StringEncoding error:NULL];
    }
    [self appendLog:OPF(@"已下载更新包：%@", path.lastPathComponent)];

    if (OPInstalledThroughTrollStore()) {
        NSURL *fileURL = [NSURL fileURLWithPath:path];
        NSURL *installURL = OPTrollStoreInstallURL(fileURL.absoluteString);
        if (installURL) {
            [self appendLog:T(@"已交给巨魔安装")];
            self.statusLabel.text = T(@"已交给巨魔安装");
            __weak typeof(self) weakSelf = self;
            [[UIApplication sharedApplication] openURL:installURL
                                               options:@{}
                                     completionHandler:^(BOOL success) {
                if (success) return;
                dispatch_async(dispatch_get_main_queue(), ^{
                    [weakSelf presentUpdateCannotOpenTrollStore:path];
                });
            }];
            return;
        }
        [self presentUpdateCannotOpenTrollStore:path];
        return;
    }

    self.statusLabel.text = T(@"更新包已下载，请选择签名软件打开");
    [self appendLog:T(@"未检测到巨魔，改为打开分享面板选择签名软件")];
    [self shareUpdateIPA:path];
}

- (void)shareUpdateIPA:(NSString *)path
{
    if (![[NSFileManager defaultManager] fileExistsAtPath:path]) return;
    NSURL *url = [NSURL fileURLWithPath:path];
    UIActivityViewController *vc = [[UIActivityViewController alloc] initWithActivityItems:@[url]
                                                                    applicationActivities:nil];
    if (vc.popoverPresentationController) {
        vc.popoverPresentationController.sourceView = self.view;
        vc.popoverPresentationController.sourceRect =
            CGRectMake(CGRectGetMidX(self.view.bounds), CGRectGetMidY(self.view.bounds), 1, 1);
    }
    [self presentViewController:vc animated:YES completion:nil];
}

- (void)presentUpdateCannotOpenTrollStore:(NSString *)path
{
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"无法调用巨魔安装")
                                                              message:T(@"请在巨魔设置里开启 URL Scheme，或改用签名软件安装。")
                                                       preferredStyle:UIAlertControllerStyleAlert];
    __weak typeof(self) weakSelf = self;
    [a addAction:[UIAlertAction actionWithTitle:T(@"选择签名软件")
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.35 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [weakSelf shareUpdateIPA:path];
        });
    }]];
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消")
                                          style:UIAlertActionStyleCancel
                                        handler:nil]];
    [self presentViewController:a animated:YES completion:nil];
}

- (void)openGroupChat
{
    UIApplication *app = [UIApplication sharedApplication];
    NSURL *group = [NSURL URLWithString:
        [NSString stringWithFormat:@"mqqapi://card/show_pslcard?src_type=internal&version=1&uin=%@&card_type=group&source=qrcode", OP_GROUP_NUMBER]];
    if (group && [app canOpenURL:group]) {
        OPDebugUI(@"打开 QQ 群卡片");
        [app openURL:group options:@{} completionHandler:nil];
        return;
    }
    NSURL *qq = [NSURL URLWithString:@"mqq://"];
    if (qq && [app canOpenURL:qq]) {
        OPDebugUI(@"QQ 已安装但群卡片打不开，打开 QQ");
        [app openURL:qq options:@{} completionHandler:nil];
        return;
    }
    [self copyGroupNumber];
}

- (UIView *)buildResourceCard
{
    UILabel *head = OPHeader(@"shippingbox.fill", @"6 · 资源");
    self.resourceHeadLabel = head;

    OPLinkRow *download = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    download.titleLabel.text = T(@"下载成品包");
    [download addTarget:self action:@selector(openReadyMade)
       forControlEvents:UIControlEventTouchUpInside];

    OPLinkRow *repo = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    repo.titleLabel.text = T(@"打开 GitHub 仓库");
    [repo addTarget:self action:@selector(openRepo)
   forControlEvents:UIControlEventTouchUpInside];

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[head, download, [self hairline], repo]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 0.0;
    [box setCustomSpacing:8.0 afterView:head];
    OPAddCardFiller(box);
    return OPCard(box);
}

- (void)openReadyMade
{
    NSURL *url = [NSURL URLWithString:@"https://pan.axooo.cn/s/3Yxnto"];
    OPDebugUI(@"打开成品网盘 %@", url);
    [[UIApplication sharedApplication] openURL:url options:@{} completionHandler:nil];
}

- (UIView *)buildCreditsCard
{
    UILabel *head = OPHeader(@"heart.fill", @"5 · 鸣谢");
    self.creditsHeadLabel = head;

    UIStackView *info = [[UIStackView alloc] initWithArrangedSubviews:@[
        [self creditsInfoRow:T(@"项目作者") value:@"xiaoli、银果集团"],
        [self creditsInfoRow:T(@"逆向与补丁思路贡献") value:@"奕帆雨顺"],
        [self creditsInfoRow:T(@"测试与反馈") value:@"xiaoli、奕帆雨顺、银果集团、开朗的2年、梓柒"],
        [self creditsInfoRow:T(@"特别鸣谢")
                       value:OPF(@"樱花祭喵%@\n银果集团%@\n梓柒%@",
                                T(@"（为此项目提供仓库）"),
                                T(@"（砸壳为我们提供调试、适配机会）"),
                                T(@"（为项目提供技术支持）"))],
    ]];
    info.axis = UILayoutConstraintAxisVertical;
    info.spacing = 16.0;

    NSArray<OPLinkRow *> *links = @[
        [self creditsRow:@"奕帆雨顺的 B 站空间" url:@"https://space.bilibili.com/498528472/"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"樱花祭喵的 B 站空间" url:@"https://space.bilibili.com/648037057"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"xiaoli 的 B 站空间" url:@"https://b23.tv/tUm3CPv"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"银果集团的 B 站空间" url:@"https://b23.tv/uLw0ctk"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"开朗的2年的 B 站空间" url:@"https://b23.tv/IMDsTrm"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"梓柒的 B 站空间" url:@"https://b23.tv/yG67UCA"
                  action:@selector(openCreditsLink:)],
        [self creditsRow:@"加入交流群 1125588087" url:nil action:@selector(openGroupChat)],
    ];
    NSMutableArray<UIView *> *linkItems = [NSMutableArray array];
    for (NSUInteger i = 0; i < links.count; i++) {
        if (i > 0) [linkItems addObject:[self hairline]];
        [linkItems addObject:links[i]];
    }

    self.creditsLinksBox = [[UIStackView alloc] initWithArrangedSubviews:linkItems];
    self.creditsLinksBox.axis = UILayoutConstraintAxisVertical;
    self.creditsLinksBox.spacing = 0.0;
    self.creditsLinksBox.hidden = YES;

    self.creditsToggleRow = [[OPLinkRow alloc] initWithFrame:CGRectZero];
    self.creditsToggleRow.titleLabel.text = [self creditsToggleTitle];
    [self.creditsToggleRow addTarget:self action:@selector(toggleCreditsLinks)
                    forControlEvents:UIControlEventTouchUpInside];

    OPLinkRow *about = [self creditsRow:@"关于本工具" url:nil action:@selector(showAbout)];

    UIStackView *box = [[UIStackView alloc] initWithArrangedSubviews:
                        @[head, info, [self hairline], self.creditsToggleRow,
                          self.creditsLinksBox, [self hairline], about]];
    box.axis = UILayoutConstraintAxisVertical;
    box.spacing = 0.0;
    [box setCustomSpacing:8.0 afterView:head];
    [box setCustomSpacing:8.0 afterView:info];
    [box setCustomSpacing:0.0 afterView:self.creditsLinksBox];
    OPAddCardFiller(box);
    return OPCard(box);
}

- (NSString *)creditsToggleTitle
{
    return self.creditsExpanded
        ? T(@"收起贡献者链接")
        : OPF(T(@"查看贡献者链接（%lu）"), (unsigned long)7);
}

- (void)toggleCreditsLinks
{
    self.creditsExpanded = !self.creditsExpanded;
    BOOL open = self.creditsExpanded;
    NSString *nextTitle = [self creditsToggleTitle];
    OPDebugUI(@"鸣谢链接 %@", open ? @"展开" : @"收起");

    /* 先把当前布局刷掉，否则第一帧高度会直接跳过去 */
    [self.view layoutIfNeeded];
    if (OPReduceMotionEnabled()) {
        self.creditsLinksBox.hidden = !open;
        self.creditsLinksBox.alpha = open ? 1.0 : 0.0;
        self.creditsToggleRow.chevronLabel.transform =
            open ? CGAffineTransformMakeRotation(M_PI_2) : CGAffineTransformIdentity;
        self.creditsToggleRow.titleLabel.text = nextTitle;
        [self.view layoutIfNeeded];
        if (UIAccessibilityIsVoiceOverRunning()) {
            UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,
                                            self.creditsToggleRow);
        }
        return;
    }
    [UIView animateWithDuration:0.28
                          delay:0
                        options:(UIViewAnimationOptionCurveEaseInOut | UIViewAnimationOptionBeginFromCurrentState)
                     animations:^{
        self.creditsLinksBox.hidden = !open;
        self.creditsLinksBox.alpha = open ? 1.0 : 0.0;
        self.creditsToggleRow.chevronLabel.transform =
            open ? CGAffineTransformMakeRotation(M_PI_2) : CGAffineTransformIdentity;
        [self.view layoutIfNeeded];
    } completion:^(BOOL finished) {
        /* 文字等动画结束再换，用交叉淡入避免生硬；被中途打断时只认最后一次状态 */
        if (self.creditsExpanded != open) return;
        [UIView transitionWithView:self.creditsToggleRow.titleLabel
                          duration:0.16
                           options:UIViewAnimationOptionTransitionCrossDissolve
                        animations:^{
            self.creditsToggleRow.titleLabel.text = nextTitle;
        } completion:^(BOOL finished) {
            if (UIAccessibilityIsVoiceOverRunning()) {
                UIAccessibilityPostNotification(UIAccessibilityLayoutChangedNotification,
                                                self.creditsToggleRow);
            }
        }];
    }];
}

- (OPChoiceSheet *)languageSheet
{
    OPChoiceSheet *sheet = [[OPChoiceSheet alloc] init];
    sheet.sheetTitle = T(@"语言");
    sheet.sheetSymbolName = @"globe";
    sheet.sheetMessage = T(@"切换后立即生效，不需要重启。");
    NSString *cur = [[NSUserDefaults standardUserDefaults] stringForKey:kOPLangDefaultsKey];
    if (cur.length == 0) cur = @"auto";
    NSMutableArray<OPChoiceItem *> *items = [NSMutableArray array];
    __weak typeof(self) weakSelf = self;
    for (NSArray<NSString *> *row in OPLangTable()) {
        NSString *code = row[0];
        NSString *name = [row[1] isEqualToString:@"跟随系统"] ? T(@"跟随系统") : row[1];
        OPChoiceItem *item = [[OPChoiceItem alloc] init];
        item.title = name;
        item.selected = [code isEqualToString:cur];
        item.action = ^{
            [[NSUserDefaults standardUserDefaults] setObject:code forKey:kOPLangDefaultsKey];
            [weakSelf applyLanguageAndReload];
        };
        [items addObject:item];
    }
    sheet.items = items;
    return sheet;
}

- (void)presentLegacyLanguageSheet
{
    NSString *cur = [[NSUserDefaults standardUserDefaults] stringForKey:kOPLangDefaultsKey];
    if (cur.length == 0) cur = @"auto";
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"语言")
                                                              message:nil
                                                       preferredStyle:UIAlertControllerStyleActionSheet];
    __weak typeof(self) weakSelf = self;
    for (NSArray<NSString *> *row in OPLangTable()) {
        NSString *code = row[0];
        NSString *name = [row[1] isEqualToString:@"跟随系统"] ? T(@"跟随系统") : row[1];
        if ([code isEqualToString:cur]) name = [name stringByAppendingString:@" ✓"];
        [a addAction:[UIAlertAction actionWithTitle:name style:UIAlertActionStyleDefault
                                           handler:^(UIAlertAction *action) {
            [[NSUserDefaults standardUserDefaults] setObject:code forKey:kOPLangDefaultsKey];
            [weakSelf applyLanguageAndReload];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:T(@"取消") style:UIAlertActionStyleCancel handler:nil]];
    if (a.popoverPresentationController) a.popoverPresentationController.barButtonItem = self.languageItem;
    [self presentViewController:a animated:YES completion:nil];
}

- (void)languageTapped
{
    if (self.busy) return;
    if (!OPUseNewDialogs()) {
        [self presentLegacyLanguageSheet];
        return;
    }
    OPChoiceSheet *sheet = [self languageSheet];
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

- (void)applyLanguageAndReload
{
    OPLoadLanguage();
    OPDebugUI(@"切换语言 → %@", OPResolvedLang());
    [self rebuildInterfacePreservingSelection];
}

- (void)rebuildInterfacePreservingSelection
{
    NSArray<NSString *> *cachedFiles = [self.files copy];
    NSString *cachedSelection = self.selectedPath;
    NSArray<NSString *> *demo = self.demoFiles;

    /* 等面板/设置切换收完再换 VC，并把文件列表直接带过去，省掉一次目录扫描 */
    dispatch_async(dispatch_get_main_queue(), ^{
        OPViewController *vc = [[OPViewController alloc] init];
        vc.demoFiles = demo;
        vc.presetFiles = cachedFiles;
        vc.presetSelectedPath = cachedSelection;
        vc.suppressUpdateCheck = YES;
        [UIView performWithoutAnimation:^{
            [self.navigationController setViewControllers:@[vc] animated:NO];
            [vc.view layoutIfNeeded];
        }];
        if (UIAccessibilityIsVoiceOverRunning()) {
            UIAccessibilityPostNotification(UIAccessibilityScreenChangedNotification, vc.view);
        }
    });
}

- (void)showAbout
{
    OPAboutSheet *sheet = [[OPAboutSheet alloc] init];
    sheet.versionText = OPAppVersionDisplayString();
    sheet.modalPresentationStyle = UIModalPresentationFormSheet;
    [self presentViewController:sheet animated:YES completion:nil];
}

/* ---- logging ---- */

- (void)appendLog:(NSString *)line
{
    NSDateFormatter *df = [[NSDateFormatter alloc] init];
    df.dateFormat = @"HH:mm:ss";
    NSString *stamp = [df stringFromDate:[NSDate date]];
    [self.logText appendFormat:@"[%@] %@\n", stamp, line];
    self.logCount++;
    if (!self.logExpanded) self.logHeader.valueLabel.text = OPF(@"%lu 条", (unsigned long)self.logCount);
    OPDebug(@"%@", line);
    self.logView.text = self.logText;
    if (self.logView.text.length > 0) {
        NSRange r = NSMakeRange(self.logView.text.length - 1, 1);
        [self.logView scrollRangeToVisible:r];
    }
}

/* ---- engine delegate ---- */

- (void)engineLog:(NSString *)line
{
    dispatch_async(dispatch_get_main_queue(), ^{ [self appendLog:line]; });
}

- (void)engineProgress:(float)progress status:(NSString *)status
{
    dispatch_async(dispatch_get_main_queue(), ^{
        if (!self.busy) return;
        if (self.progress.hidden) {
            self.progress.hidden = NO;
            OPDebugUI(@"进度条由隐藏 → 显示（frame=%@）", NSStringFromCGRect(self.progress.frame));
        }
        float overall = progress;
        if (self.batchRunning) {
            if (self.batchWeightTotal > 0) {
                double done = (double)self.batchWeightDone +
                              (double)self.batchWeightCurrent * (double)progress;
                overall = (float)(done / (double)self.batchWeightTotal);
            } else {
                overall = self.batchTotal
                    ? ((float)self.batchIndex + progress) / (float)self.batchTotal
                    : progress;
            }
        }
        if (overall < 0.0f) overall = 0.0f;
        if (overall > 1.0f) overall = 1.0f;
        self.lastProgressValue = overall;
        [self.progress setProgress:overall animated:YES];
        self.progress.accessibilityValue = [NSString stringWithFormat:@"%d%%",
                                            (int)lroundf(overall * 100.0f)];
        if (!self.cancelling) {
            self.progressStepText = status;
            [self updateBusyStatusLabel];
            [self announceProgressIfNeeded:overall];
        }
        int bucket = (int)(progress * 20.0f);      /* 每 5% 记一条，避免日志爆量 */
        if (bucket != self.lastProgressBucket) {
            self.lastProgressBucket = bucket;
            OPDebugUI(@"progress %.0f%% · %@ · bar=%@ h=%.1f", progress * 100.0, status,
                      NSStringFromCGRect(self.progress.frame), CGRectGetHeight(self.progress.frame));
        }
    });
}

@end

/* ------------------------------------------------------------------ */
/* App delegate + entry point                                          */
/* ------------------------------------------------------------------ */

@interface OPAppDelegate : UIResponder <UIApplicationDelegate>
@property (nonatomic, strong) UIWindow *window;
@property (nonatomic, copy) NSString *lastImportSignature;
@property (nonatomic, strong) NSMutableSet<NSString *> *activeImports;
@property (nonatomic, assign) CFAbsoluteTime lastImportTime;
@end

@implementation OPAppDelegate

- (NSMutableSet<NSString *> *)activeImports
{
    if (!_activeImports) _activeImports = [NSMutableSet set];
    return _activeImports;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)launchOptions
{
    OPInstallExceptionLogger();
    OPMigrateSettingsIfNeeded();
    if ([[NSUserDefaults standardUserDefaults] boolForKey:@"OPDebugEnabled"]) {
        gOPDebugOn = YES;
        gOPDebugStart = CFAbsoluteTimeGetCurrent();
    }

    OPDebugSys(@"didFinishLaunching · %@", OPEnvironmentSummary());
    OPDebugSys(@"launchOptions keys=%@", launchOptions.allKeys);
    OPDebugSys(@"launchURL=%@", launchOptions[UIApplicationLaunchOptionsURLKey]);

    self.window = [[UIWindow alloc] initWithFrame:[UIScreen mainScreen].bounds];

    OPViewController *vc = [[OPViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    if (@available(iOS 11.0, *)) nav.navigationBar.prefersLargeTitles = YES;

    self.window.rootViewController = nav;

    [self.window makeKeyAndVisible];

    /* 在用户能点「开始处理」之前清掉上次崩溃留下的 .partial，避免误删正在写的文件 */
    OPCleanPartialOutputs();
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(3.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{
        OPCleanInbox(600.0, self.activeImports);
    });
    dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(1.0 * NSEC_PER_SEC)),
                   dispatch_get_main_queue(), ^{ [self importPendingInboxFiles]; });

    NSURL *launchURL = launchOptions[UIApplicationLaunchOptionsURLKey];
    if (launchURL.isFileURL) {
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)(0.4 * NSEC_PER_SEC)),
                       dispatch_get_main_queue(), ^{
            [self importURL:launchURL];
        });
    }
    return YES;
}

- (void)applicationDidEnterBackground:(UIApplication *)application
{
    OPDebugSys(@"进入后台 · 进程 %.0f MB", OPResidentMB());
}

- (void)applicationWillEnterForeground:(UIApplication *)application
{
    OPDebugSys(@"回到前台 · 进程 %.0f MB", OPResidentMB());
    [self importPendingInboxFiles];
}

- (void)applicationDidReceiveMemoryWarning:(UIApplication *)application
{
    OPDebugWarn(@"收到内存警告 · 进程 %.0f MB", OPResidentMB());
}

- (BOOL)application:(UIApplication *)app openURL:(NSURL *)url
            options:(NSDictionary<UIApplicationOpenURLOptionsKey, id> *)options
{
    OPDebugSys(@"openURL %@ file=%d options=%@", url, (int)url.isFileURL, options);
    if (!url.isFileURL) return NO;
    [self importURL:url];
    return YES;
}

- (BOOL)application:(UIApplication *)application
            openURL:(NSURL *)url
  sourceApplication:(NSString *)sourceApplication
         annotation:(id)annotation
{
    if (!url.isFileURL) return NO;
    [self importURL:url];
    return YES;
}

- (BOOL)application:(UIApplication *)application handleOpenURL:(NSURL *)url
{
    if (!url.isFileURL) return NO;
    [self importURL:url];
    return YES;
}

- (void)importURL:(NSURL *)url
{
    if (!url.isFileURL) return;
    NSFileManager *fm = [NSFileManager defaultManager];
    NSString *docs = OPDocumentsPath();
    NSString *inbox = [docs stringByAppendingPathComponent:@"Inbox"];
    NSString *name = url.lastPathComponent.length ? url.lastPathComponent : @"Minecraft.ipa";
    if (![name.pathExtension.lowercaseString isEqualToString:@"ipa"]) {
        name = [name stringByAppendingPathExtension:@"ipa"];
    }

    NSDictionary *srcAttrs = [fm attributesOfItemAtPath:url.path error:NULL];
    unsigned long long srcSize = [srcAttrs[NSFileSize] unsignedLongLongValue];
    if (!srcAttrs) {
        /* File Provider 的原始 URL 常常读不到属性（无权限）；只要同名文件已在，就当已导入 */
        NSString *maybe = [docs stringByAppendingPathComponent:name];
        if ([fm fileExistsAtPath:maybe]) {
            OPDebug(@"源不可读但同名文件已存在，忽略：%@", name);
            if ([url.path hasPrefix:inbox]) [fm removeItemAtPath:url.path error:NULL];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OPImportedFile" object:maybe];
            return;
        }
    }
    OPDebugIO(@"收到分享文件 %@ · %.1f MB · 来源=%@", name, srcSize / 1048576.0,
              [url.path hasPrefix:inbox] ? @"Inbox" : url.path);

    /* 同一个文件经常被投递两次（launchOptions + openURL），10 秒内同尺寸同名直接忽略 */
    NSString *signature = [NSString stringWithFormat:@"%@|%llu", name, srcSize];
    CFAbsoluteTime now = CFAbsoluteTimeGetCurrent();
    if (self.lastImportSignature.length &&
        [self.lastImportSignature isEqualToString:signature] &&
        (now - self.lastImportTime) < 10.0) {
        OPDebugWarn(@"忽略重复投递：%@（%.1f s 内第二次）", name, now - self.lastImportTime);
        if ([url.path hasPrefix:inbox]) [fm removeItemAtPath:url.path error:NULL];
        return;
    }
    self.lastImportSignature = signature;
    self.lastImportTime = now;

    /* 安全作用域必须在拿到 URL 的当下申请（主线程），否则系统会把 extension 收回 */
    BOOL scoped = [url startAccessingSecurityScopedResource];
    OPDebugIO(@"安全作用域=%@ path=%@", scoped ? @"是" : @"否", url.path);

    /* 大文件复制放后台：分享进来时界面不卡，启动瞬间也不会因为容器没就绪而失败 */
    [self.activeImports addObject:url.path];
    dispatch_async(dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
        NSFileManager *bg = [NSFileManager defaultManager];
        NSError *err = nil;
        [bg createDirectoryAtPath:docs withIntermediateDirectories:YES attributes:nil error:NULL];

        NSString *existing = [docs stringByAppendingPathComponent:name];
        NSDictionary *existAttrs = [bg attributesOfItemAtPath:existing error:NULL];
        if (existAttrs && [existAttrs[NSFileSize] unsignedLongLongValue] == srcSize) {
            OPDebug(@"已存在同名同尺寸文件，复用而不重复导入：%@", name);
            if ([url.path hasPrefix:inbox]) [bg removeItemAtPath:url.path error:NULL];
            if (scoped) [url stopAccessingSecurityScopedResource];
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.activeImports removeObject:url.path];
                [[NSNotificationCenter defaultCenter] postNotificationName:@"OPImportedFile" object:existing];
            });
            return;
        }

        NSString *dest = existing;
        int i = 2;
        while ([bg fileExistsAtPath:dest]) {
            NSString *stem = [name stringByDeletingPathExtension];
            dest = [docs stringByAppendingPathComponent:[NSString stringWithFormat:@"%@_%d.ipa", stem, i++]];
        }

        NSFileCoordinator *coord = [[NSFileCoordinator alloc] initWithFilePresenter:nil];
        NSError *coordErr = nil;
        __block BOOL ok = NO;
        __block NSError *copyErr = nil;
        [coord coordinateReadingItemAtURL:url options:0 error:&coordErr byAccessor:^(NSURL *readURL) {
            NSError *inner = nil;
            ok = [bg copyItemAtPath:readURL.path toPath:dest error:&inner];
            if (!ok) {
                /* 分享刚落地的文件可能还在写入，稍等再试一次 */
                [NSThread sleepForTimeInterval:0.8];
                inner = nil;
                ok = [bg copyItemAtPath:readURL.path toPath:dest error:&inner];
            }
            copyErr = inner;
        }];
        err = copyErr ?: coordErr;

        if (scoped) [url stopAccessingSecurityScopedResource];

        if (!ok) {
            NSString *already = [docs stringByAppendingPathComponent:name];
            if ([bg fileExistsAtPath:already]) {
                OPDebug(@"复制失败但同名文件已存在，按已导入处理：%@", name);
                dispatch_async(dispatch_get_main_queue(), ^{
                    [self.activeImports removeObject:url.path];
                    [[NSNotificationCenter defaultCenter] postNotificationName:@"OPImportedFile" object:already];
                });
                return;
            }
            OPDebugErr(@"复制失败：%@ → %@：%@", url.path, dest, err.localizedDescription);
            dispatch_async(dispatch_get_main_queue(), ^{
                [self.activeImports removeObject:url.path];
                [self notifyImportFailure:name error:err];
            });
            return;
        }

        if ([url.path hasPrefix:inbox]) {
            [bg removeItemAtPath:url.path error:NULL];
            OPDebugIO(@"导入后清理 Inbox 原件：%@", url.lastPathComponent);
        }
        OPDebugIO(@"导入完成 → %@", dest.lastPathComponent);
        dispatch_async(dispatch_get_main_queue(), ^{
            [self.activeImports removeObject:url.path];
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OPImportedFile" object:dest];
        });
    });
}

- (void)importPendingInboxFiles
{
    NSString *docs = OPDocumentsPath();
    NSString *inbox = [docs stringByAppendingPathComponent:@"Inbox"];
    NSFileManager *fm = [NSFileManager defaultManager];
    NSArray<NSString *> *items = [fm contentsOfDirectoryAtPath:inbox error:NULL];
    NSDate *now = [NSDate date];
    for (NSString *n in items) {
        if (![n.pathExtension.lowercaseString isEqualToString:@"ipa"]) continue;
        NSString *p = [inbox stringByAppendingPathComponent:n];
        NSDictionary *attrs = [fm attributesOfItemAtPath:p error:NULL];
        NSDate *m = attrs[NSFileModificationDate];
        if (m && [now timeIntervalSinceDate:m] > 600) continue;   /* 只捞 10 分钟内新到的 */
        OPDebugIO(@"Inbox 兜底导入：%@", n);
        [self importURL:[NSURL fileURLWithPath:p]];
    }
}

- (void)notifyImportFailure:(NSString *)name error:(NSError *)err
{
    UIWindow *win = self.window;
    UIViewController *top = win.rootViewController;
    while (top.presentedViewController) top = top.presentedViewController;
    if (!top) return;
    BOOL noPerm = [err.domain isEqualToString:NSCocoaErrorDomain] &&
                  (err.code == NSFileReadNoPermissionError || err.code == NSFileNoSuchFileError);
    NSString *msg = noPerm
        ? OPF(T(@"这个位置的文件不允许直接读取，请点下面按钮手动选一次：\n%@"), name)
        : [NSString stringWithFormat:@"%@\n%@", name, err.localizedDescription ?: T(@"未知错误")];
    UIAlertController *a = [UIAlertController alertControllerWithTitle:T(@"导入失败")
                                                              message:msg
                                                       preferredStyle:UIAlertControllerStyleAlert];
    [a addAction:[UIAlertAction actionWithTitle:T(@"从「文件」选择")
                                          style:UIAlertActionStyleDefault
                                        handler:^(UIAlertAction *x) {
        [[NSNotificationCenter defaultCenter] postNotificationName:@"OPPickFile" object:nil];
    }]];
    if ([[NSFileManager defaultManager] fileExistsAtPath:OPDebugPath()]) {
        [a addAction:[UIAlertAction actionWithTitle:T(@"分享日志")
                                              style:UIAlertActionStyleDefault
                                            handler:^(UIAlertAction *x) {
            [[NSNotificationCenter defaultCenter] postNotificationName:@"OPShareDebugLog" object:nil];
        }]];
    }
    [a addAction:[UIAlertAction actionWithTitle:T(@"好") style:UIAlertActionStyleDefault handler:nil]];
    [top presentViewController:a animated:YES completion:nil];
}

@end

/* CLI mode: OreUIPatcher patch <in.ipa> <out.ipa> */

@interface OPCLIDelegate : NSObject <OPEngineDelegate>
@end

@implementation OPCLIDelegate
- (void)engineLog:(NSString *)line { fprintf(stderr, "%s\n", line.UTF8String); }
- (void)engineProgress:(float)p status:(NSString *)s {
    fprintf(stderr, "[%.0f%%] %s\n", p * 100, s.UTF8String);
}
@end

static int runIconsFrom(const char *srcPath, const char *outDir);


static UIImage *OPScaledIcon(UIImage *src, CGFloat px)
{
    CGImageRef cg = src.CGImage;
    if (!cg) return nil;
    CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
    CGContextRef ctx = CGBitmapContextCreate(NULL, (size_t)px, (size_t)px, 8, 0, cs,
                                             kCGImageAlphaNoneSkipLast | kCGBitmapByteOrderDefault);
    CGColorSpaceRelease(cs);
    if (!ctx) return nil;
    CGContextSetRGBFillColor(ctx, 1, 1, 1, 1);
    CGContextFillRect(ctx, CGRectMake(0, 0, px, px));
    CGContextSetInterpolationQuality(ctx, kCGInterpolationHigh);
    CGContextDrawImage(ctx, CGRectMake(0, 0, px, px), cg);
    CGImageRef out = CGBitmapContextCreateImage(ctx);
    CGContextRelease(ctx);
    if (!out) return nil;
    UIImage *img = [UIImage imageWithCGImage:out scale:1.0 orientation:UIImageOrientationUp];
    CGImageRelease(out);
    return img;
}

static int runIconsFrom(const char *srcPath, const char *outDir)
{
    NSData *data = [NSData dataWithContentsOfFile:[NSString stringWithUTF8String:srcPath]];
    fprintf(stderr, "data=%lu err=%s\n", (unsigned long)data.length, data ? "none" : strerror(errno));
    UIImage *src = data ? [UIImage imageWithData:data] : nil;
    if (!src && data) {
        CGImageSourceRef isrc = CGImageSourceCreateWithData((__bridge CFDataRef)data, NULL);
        if (isrc) {
            CGImageRef cg = CGImageSourceCreateImageAtIndex(isrc, 0, NULL);
            if (cg) { src = [UIImage imageWithCGImage:cg]; CGImageRelease(cg); }
            CFRelease(isrc);
        }
    }
    if (!src) { fprintf(stderr, "cannot load source\n"); return 1; }
    fprintf(stderr, "source %.0fx%.0f\n", src.size.width, src.size.height);
    int sizes[] = {29, 40, 58, 60, 76, 80, 87, 120, 152, 167, 180, 1024};
    NSString *dir = [NSString stringWithUTF8String:outDir];
    for (int i = 0; i < 12; i++) {
        UIImage *img = OPScaledIcon(src, (CGFloat)sizes[i]);
        NSData *png = img ? UIImagePNGRepresentation(img) : nil;
        if (!png) { fprintf(stderr, "render fail %d\n", sizes[i]); return 1; }
        NSString *out = [dir stringByAppendingPathComponent:
                         [NSString stringWithFormat:@"icon_%d.png", sizes[i]]];
        if (![png writeToFile:out atomically:YES]) {
            fprintf(stderr, "write fail %s\n", out.UTF8String);
            return 1;
        }
        printf("wrote icon_%d.png %lu\n", sizes[i], (unsigned long)png.length);
    }
    return 0;
}

static int runIcon(int argc, char *argv[])
{
    if (argc < 3) return 2;
    CGFloat size = (CGFloat)atof(argv[2]);
    NSString *out = (argc > 3) ? [NSString stringWithUTF8String:argv[3]]
                               : [OPDocumentsPath()
                                  stringByAppendingPathComponent:@"AppIcon.png"];

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 1.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(size, size) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        CGColorSpaceRef cs = CGColorSpaceCreateDeviceRGB();
        CGFloat colors[8] = {0.08f, 0.42f, 0.95f, 1.0f, 0.03f, 0.24f, 0.66f, 1.0f};
        CGGradientRef g = CGGradientCreateWithColorComponents(cs, colors, NULL, 2);
        CGContextDrawLinearGradient(cg, g, CGPointMake(0, 0), CGPointMake(size, size), 0);
        CGGradientRelease(g);
        CGColorSpaceRelease(cs);

        UIFont *big = [UIFont systemFontOfSize:size * 0.30 weight:UIFontWeightBold];
        UIFont *small = [UIFont systemFontOfSize:size * 0.115 weight:UIFontWeightSemibold];
        NSMutableParagraphStyle *ps = [[NSMutableParagraphStyle alloc] init];
        ps.alignment = NSTextAlignmentCenter;
        NSDictionary *a1 = @{NSFontAttributeName: big, NSForegroundColorAttributeName: [UIColor whiteColor],
                             NSParagraphStyleAttributeName: ps};
        NSDictionary *a2 = @{NSFontAttributeName: small,
                             NSForegroundColorAttributeName: [UIColor colorWithWhite:1.0 alpha:0.82],
                             NSParagraphStyleAttributeName: ps};
        NSString *t1 = @"OreUI";
        NSString *t2 = @"PATCHER";
        CGSize s1 = [t1 sizeWithAttributes:a1];
        CGSize s2 = [t2 sizeWithAttributes:a2];
        CGFloat total = s1.height + size * 0.02 + s2.height;
        CGFloat y = (size - total) / 2.0;
        [t1 drawInRect:CGRectMake(0, y, size, s1.height) withAttributes:a1];
        [t2 drawInRect:CGRectMake(0, y + s1.height + size * 0.02, size, s2.height) withAttributes:a2];
    }];
    NSData *png = UIImagePNGRepresentation(img);
    BOOL ok = png && [png writeToFile:out options:NSDataWritingAtomic error:NULL];
    NSLog(@"icon %@ ok=%d", out, (int)ok);
    return ok ? 0 : 1;
}

static int runLocate(const char *path)
{
    char err[512] = {0};
    mo_t mo;
    int fd = -1;
    mo_cand cand;
    memset(&cand, 0, sizeof(cand));
    if (mo_open(&mo, path, &fd, err, sizeof(err)) != 0) {
        fprintf(stderr, "open failed: %s\n", err);
        return 1;
    }
    int rc = mo_locate(&mo, &cand, err, sizeof(err));
    if (rc != 0) {
        fprintf(stderr, "locate failed: %s\n", err);
        mo_close(&mo, fd);
        return 1;
    }
    printf("method=%s offset=0x%08llX score=%d base=%d patched=%d why=%s\n",
           cand.method, (unsigned long long)cand.off, cand.score, cand.base_score,
           cand.patched, cand.why);
    mo_close(&mo, fd);
    return 0;
}

static int runInspect(const char *path)
{
    OPCLIDelegate *del = [[OPCLIDelegate alloc] init];
    OPEngine *eng = [[OPEngine alloc] init];
    eng.delegate = del;
    NSString *err = nil;
    NSDictionary *res = [eng inspectIPA:[NSString stringWithUTF8String:path] error:&err];
    if (!res) {
        fprintf(stderr, "FAILED: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    NSString *method = res[@"method"] ?: @"?";
    NSString *why = res[@"why"] ?: @"?";
    NSString *version = res[@"version"] ?: @"?";
    NSString *build = res[@"build"] ?: @"?";
    NSString *bundle = res[@"bundleId"] ?: @"?";
    NSString *exe = res[@"exe"] ?: @"?";
    printf("patched=%d method=%s offset=0x%08llX score=%d why=%s version=%s (%s) bundle=%s exe=%s bin=%llu\n",
           [res[@"patched"] intValue], method.UTF8String,
           [res[@"offset"] unsignedLongLongValue], [res[@"score"] intValue], why.UTF8String,
           version.UTF8String, build.UTF8String, bundle.UTF8String, exe.UTF8String,
           [res[@"binSize"] unsignedLongLongValue]);
    return 0;
}

static int runTrollStoreCheck(void)
{
    UIApplication *app = [UIApplication sharedApplication];
    BOOL canMagnifier = [app canOpenURL:[NSURL URLWithString:@"apple-magnifier://"]];
    BOOL canTrollStore = [app canOpenURL:[NSURL URLWithString:@"trollstore://"]];
    printf("installedThroughTrollStore=%d canMagnifierScheme=%d canTrollstoreScheme=%d\n",
           OPInstalledThroughTrollStore() ? 1 : 0, canMagnifier ? 1 : 0, canTrollStore ? 1 : 0);
    return 0;
}

static int runUpdateParseTest(void)
{
    int failures = 0;
    NSString *digestHex = [@"a" stringByPaddingToLength:64 withString:@"a" startingAtIndex:0];
    NSString *digestField = [@"sha256:" stringByAppendingString:digestHex];
    NSString *trustedURL = @"https://github.com/Xiaobumoxie/oreui-patcher-ios/releases/download/v9.9.9/OreUI-Patcher-9.9.9.ipa";
    NSString *httpURL = @"http://github.com/Xiaobumoxie/oreui-patcher-ios/releases/download/v9.9.9/OreUI-Patcher-9.9.9.ipa";
    NSString *untrustedURL = @"https://example.com/OreUI-Patcher-9.9.9.ipa";
    NSString *wrongRepoURL = @"https://github.com/SomeoneElse/oreui-patcher-ios/releases/download/v9.9.9/OreUI-Patcher-9.9.9.ipa";
    NSString *objectsURL = @"https://objects.githubusercontent.com/github-production-release-asset-123/OreUI-Patcher-9.9.9.ipa";

    NSDictionary *(^asset)(NSString *, NSString *, NSString *) =
        ^NSDictionary *(NSString *name, NSString *url, NSString *digest) {
            if (digest) return @{@"name": name, @"browser_download_url": url, @"digest": digest};
            return @{@"name": name, @"browser_download_url": url};
        };

    NSArray *cases = @[
        @{@"name": @"trusted https + digest", @"ok": @YES, @"url": trustedURL, @"digest": digestHex,
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", trustedURL, digestField)]}},
        @{@"name": @"http URL rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", httpURL, digestField)]}},
        @{@"name": @"untrusted host rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", untrustedURL, digestField)]}},
        @{@"name": @"wrong repo path rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", wrongRepoURL, digestField)]}},
        @{@"name": @"missing digest rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", trustedURL, nil)]}},
        @{@"name": @"malformed digest rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", trustedURL, @"sha256:not-hex")]}},
        @{@"name": @"direct asset host accepted", @"ok": @YES, @"url": objectsURL, @"digest": digestHex,
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", objectsURL, digestField)]}},
        @{@"name": @"valid asset fallback", @"ok": @YES, @"url": trustedURL, @"digest": digestHex,
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-custom.ipa", trustedURL, digestField)]}},
        @{@"name": @"javascript URL rejected", @"ok": @YES, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @"v9.9.9",
                     @"assets": @[asset(@"OreUI-Patcher-9.9.9.ipa", @"javascript:alert(1)", digestField)]}},
        @{@"name": @"invalid tag rejected", @"ok": @NO, @"url": [NSNull null], @"digest": [NSNull null],
          @"json": @{@"tag_name": @123, @"assets": @"not-an-array"}}
    ];
    for (NSDictionary *test in cases) {
        NSString *tag = nil;
        NSString *body = nil;
        NSString *download = nil;
        NSString *digest = nil;
        BOOL ok = OPParseLatestRelease(test[@"json"], &tag, &body, &download, &digest);
        id expectedURL = test[@"url"];
        id expectedDigest = test[@"digest"];
        BOOL urlOK = [expectedURL isKindOfClass:[NSString class]]
            ? [download isEqualToString:(NSString *)expectedURL] : download == nil;
        BOOL digestOK = [expectedDigest isKindOfClass:[NSString class]]
            ? [digest isEqualToString:(NSString *)expectedDigest] : digest == nil;
        BOOL pass = (ok == [test[@"ok"] boolValue]) && urlOK && digestOK;
        printf("parse %-32s %s\n", [test[@"name"] UTF8String], pass ? "OK" : "FAIL");
        if (!pass) {
            printf("  got ok=%d download=%s digest=%s\n", ok ? 1 : 0,
                   (download ?: @"(none)").UTF8String, (digest ?: @"(none)").UTF8String);
            failures++;
        }
    }

    NSArray *trustedURLs = @[trustedURL,
                             @"https://objects.githubusercontent.com/github-production-release-asset-1/x.ipa",
                             @"https://release-assets.githubusercontent.com/x.ipa"];
    for (NSString *u in trustedURLs) {
        BOOL pass = OPIsTrustedUpdateURL(u);
        printf("url trusted   %-55s %s\n", u.UTF8String, pass ? "OK" : "FAIL");
        if (!pass) failures++;
    }
    NSArray *untrustedURLs = @[httpURL, untrustedURL, wrongRepoURL,
                               @"https://github.com@evil.example/x.ipa",
                               @"https://raw.githubusercontent.com/Xiaobumoxie/oreui-patcher-ios/main/x.ipa"];
    for (NSString *u in untrustedURLs) {
        BOOL pass = !OPIsTrustedUpdateURL(u);
        printf("url untrusted %-55s %s\n", u.UTF8String, pass ? "OK" : "FAIL");
        if (!pass) failures++;
    }

    NSString *infoPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_update_security_info.plist"];
    NSString *ipaPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_update_security.ipa"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm removeItemAtPath:infoPath error:NULL];
    [fm removeItemAtPath:ipaPath error:NULL];
    NSString *plist = @"<?xml version=\"1.0\" encoding=\"UTF-8\"?>\n"
                      @"<!DOCTYPE plist PUBLIC \"-//Apple//DTD PLIST 1.0//EN\" \"http://www.apple.com/DTDs/PropertyList-1.0.dtd\">\n"
                      @"<plist version=\"1.0\"><dict>\n"
                      @"<key>CFBundleShortVersionString</key><string>9.9.9</string>\n"
                      @"<key>CFBundleIdentifier</key><string>com.example.updatesecuritytest</string>\n"
                      @"</dict></plist>\n";
    NSError *writeError = nil;
    BOOL setupOK = [plist writeToFile:infoPath atomically:YES encoding:NSUTF8StringEncoding error:&writeError];
    if (setupOK) {
        zip_writer zw;
        memset(&zw, 0, sizeof(zw));
        char zerr[512] = {0};
        setupOK = zw_open(&zw, ipaPath.fileSystemRepresentation, zerr, sizeof(zerr)) == 0;
        if (setupOK) {
            setupOK = zw_add_file(&zw, "Payload/Test.app/Info.plist",
                                  infoPath.fileSystemRepresentation, 0644,
                                  zerr, sizeof(zerr)) == 0;
        }
        if (setupOK) {
            setupOK = zw_finish(&zw, zerr, sizeof(zerr)) == 0;
            if (!setupOK) zw_abort(&zw);
        } else {
            zw_abort(&zw);
        }
    }
    if (!setupOK) {
        printf("validate setup %-32s FAIL\n", "test IPA");
        failures++;
    } else {
        NSString *actual = OPSHA256File(ipaPath);
        NSString *missing = OPValidateUpdateIPA(ipaPath, @"v9.9.9", nil);
        NSString *malformed = OPValidateUpdateIPA(ipaPath, @"v9.9.9", @"sha256:not-hex");
        NSString *wrong = OPValidateUpdateIPA(ipaPath, @"v9.9.9",
                                              [@"0" stringByPaddingToLength:64 withString:@"0" startingAtIndex:0]);
        NSString *correct = actual.length
            ? OPValidateUpdateIPA(ipaPath, @"v9.9.9", actual)
            : @"test hash unavailable";
        BOOL missingOK = missing.length > 0;
        BOOL malformedOK = malformed.length > 0;
        BOOL wrongOK = wrong.length > 0;
        BOOL correctOK = actual.length > 0 && correct == nil;
        printf("validate missing digest            %s\n", missingOK ? "OK" : "FAIL");
        printf("validate malformed digest          %s\n", malformedOK ? "OK" : "FAIL");
        printf("validate wrong hash                %s\n", wrongOK ? "OK" : "FAIL");
        printf("validate exact digest              %s\n", correctOK ? "OK" : "FAIL");
        if (!missingOK) failures++;
        if (!malformedOK) failures++;
        if (!wrongOK) failures++;
        if (!correctOK) failures++;
    }
    [fm removeItemAtPath:infoPath error:NULL];
    [fm removeItemAtPath:ipaPath error:NULL];
    printf("UPDATEPARSETEST %s\n", failures ? "FAILED" : "OK");
    return failures ? 1 : 0;
}

static int runSettingsMigrationTest(void)
{
    NSUserDefaults *d = [NSUserDefaults standardUserDefaults];
    NSArray<NSString *> *keys = @[kOPModernUIStyleKey, @"OPDebugEnabled", @"OPLastMode",
                                  @"OPCompressionLevel", @"OPBundleID",
                                  @"OPSettingsSchemaVersion", @"OPLastVersion"];
    NSMutableDictionary<NSString *, id> *old = [NSMutableDictionary dictionary];
    for (NSString *key in keys) {
        id value = [d objectForKey:key];
        if (value) old[key] = value;
    }

    [d removeObjectForKey:@"OPSettingsSchemaVersion"];
    [d removeObjectForKey:@"OPLastVersion"];
    [d setBool:NO forKey:kOPModernUIStyleKey];
    [d setBool:YES forKey:@"OPDebugEnabled"];
    [d setInteger:OPShaderModeIndex forKey:@"OPLastMode"];
    [d setInteger:9 forKey:@"OPCompressionLevel"];
    [d setObject:@"com.example.migrationtest" forKey:@"OPBundleID"];

    OPMigrateSettingsIfNeeded();

    NSString *expectedVersion = [[NSBundle mainBundle] infoDictionary][@"CFBundleShortVersionString"] ?: @"";
    BOOL preservedStyle = [d objectForKey:kOPModernUIStyleKey] && ![d boolForKey:kOPModernUIStyleKey];
    BOOL preservedDebug = [d boolForKey:@"OPDebugEnabled"];
    BOOL preservedMode = [d integerForKey:@"OPLastMode"] == OPShaderModeIndex;
    BOOL preservedCompression = [d integerForKey:@"OPCompressionLevel"] == 9;
    BOOL preservedBundle = [[d stringForKey:@"OPBundleID"] isEqualToString:@"com.example.migrationtest"];
    BOOL schemaOK = [d integerForKey:@"OPSettingsSchemaVersion"] == 1;
    BOOL versionOK = [[d stringForKey:@"OPLastVersion"] isEqualToString:expectedVersion];
    BOOL ok = preservedStyle && preservedDebug && preservedMode && preservedCompression &&
              preservedBundle && schemaOK && versionOK;
    printf("settings migration: style=%d debug=%d mode=%d compression=%d bundle=%d schema=%ld lastVersion=%s ok=%d\n",
           preservedStyle, preservedDebug, preservedMode, preservedCompression, preservedBundle,
           (long)[d integerForKey:@"OPSettingsSchemaVersion"],
           ([d stringForKey:@"OPLastVersion"] ?: @"(nil)").UTF8String, ok);

    for (NSString *key in keys) {
        if (old[key]) [d setObject:old[key] forKey:key];
        else [d removeObjectForKey:key];
    }
    [d synchronize];
    return ok ? 0 : 1;
}

static int runTrollStoreURLTest(const char *path)
{
    NSString *fileURL = [NSURL fileURLWithPath:[NSString stringWithUTF8String:path]].absoluteString;
    NSURL *installURL = OPTrollStoreInstallURL(fileURL);
    printf("%s\n", (installURL.absoluteString ?: @"(nil)").UTF8String);
    return installURL ? 0 : 1;
}

static int runDownloadTest(const char *urlString, const char *version)
{
    OPDownloadSheet *sheet = [[OPDownloadSheet alloc] init];
    sheet.urlString = [NSString stringWithUTF8String:urlString];
    sheet.fileName = @"update.ipa";
    sheet.destinationPath = [NSTemporaryDirectory() stringByAppendingPathComponent:@"op_downloadtest.ipa"];
    __block BOOL done = NO;
    __block NSString *saved = nil;
    __block NSError *err = nil;
    sheet.onFinished = ^(NSString *path, NSError *error) {
        saved = path;
        err = error;
        done = YES;
    };
    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 390, 844)];
    win.rootViewController = sheet;
    [win makeKeyAndVisible];
    [sheet loadViewIfNeeded];
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:30.0];
    while (!done && [limit timeIntervalSinceNow] > 0) {
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                 beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
    }
    if (!done) {
        fprintf(stderr, "download test timed out\n");
        return 1;
    }
    if (err || saved.length == 0) {
        fprintf(stderr, "download failed: %s\n", (err.localizedDescription ?: @"unknown").UTF8String);
        return 1;
    }
    const char *shaEnv = getenv("OP_UPDATE_SHA256");
    NSString *expectedSHA = (shaEnv && *shaEnv) ? [NSString stringWithUTF8String:shaEnv] : nil;
    NSString *verifyError = OPValidateUpdateIPA(saved, [NSString stringWithUTF8String:version], expectedSHA);
    printf("downloaded=%s bytes=%llu verified=%d error=%s\n",
           saved.UTF8String,
           [[[NSFileManager defaultManager] attributesOfItemAtPath:saved error:NULL][NSFileSize] unsignedLongLongValue],
           verifyError.length == 0 ? 1 : 0,
           (verifyError ?: @"").UTF8String);
    return verifyError.length == 0 ? 0 : 1;
}

static int runUpdateFlowTest(const char *ipaPath, const char *version)
{
    OPViewController *vc = [[OPViewController alloc] init];
    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, 390, 844)];
    win.rootViewController = nav;
    [win makeKeyAndVisible];
    [vc loadViewIfNeeded];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    NSString *path = [NSString stringWithUTF8String:ipaPath];
    const char *shaEnv = getenv("OP_UPDATE_SHA256");
    NSString *expectedSHA = (shaEnv && *shaEnv) ? [NSString stringWithUTF8String:shaEnv] : nil;
    [vc downloadedUpdate:path error:nil version:[NSString stringWithUTF8String:version] digest:expectedSHA];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.2]];
    UIViewController *presented = vc.presentedViewController;
    printf("presented=%s trollstore=%d\n",
           presented ? NSStringFromClass(presented.class).UTF8String : "(none)",
           OPInstalledThroughTrollStore() ? 1 : 0);
    return presented ? 0 : 1;
}

static int runUpdateDemo(int argc, char *argv[]);


static int runUpdateDemo(int argc, char *argv[])
{
    if (argc < 7) {
        fprintf(stderr, "usage: OreUIPatcher updatedemo <w> <h> <scale> <out.png> <notesfile>\n");
        return 2;
    }
    CGFloat w = (CGFloat)atof(argv[2]);
    CGFloat h = (CGFloat)atof(argv[3]);
    NSString *out = [NSString stringWithUTF8String:argv[5]];
    NSString *notesPath = [NSString stringWithUTF8String:argv[6]];
    NSString *raw = [NSString stringWithContentsOfFile:notesPath encoding:NSUTF8StringEncoding error:NULL];

    OPUpdateSheet *sheet = [[OPUpdateSheet alloc] init];
    sheet.versionText = @"1.8.1";
    sheet.notes = OPPlainReleaseNotes(raw ?: @"- 示例更新日志\n- 第二行");
    sheet.installHint = OPInstalledThroughTrollStore()
        ? [@[T(@"检测到巨魔：下载完成后会自动调用巨魔安装。"),
             T(@"如果打开了「放大器」，请在巨魔设置里开启 URL Scheme。")]
           componentsJoinedByString:@"\n"]
        : T(@"未检测到巨魔：下载完成后请选择签名软件打开更新包。");

    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    win.rootViewController = sheet;
    [win makeKeyAndVisible];
    [sheet loadViewIfNeeded];
    sheet.view.frame = win.bounds;
    [sheet.view setNeedsLayout];
    [sheet.view layoutIfNeeded];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    [sheet.view layoutIfNeeded];
    fprintf(stderr, "about frame=%s subviews=%lu\n", NSStringFromCGRect(sheet.view.frame).UTF8String, (unsigned long)sheet.view.subviews.count);

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 2.0;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        UIGraphicsPushContext(cg);
        [win.layer renderInContext:cg];
        UIGraphicsPopContext();
    }];
    NSData *png = UIImagePNGRepresentation(img);
    BOOL ok = [png writeToFile:out atomically:YES];
    printf("updatedemo %s ok=%d bytes=%lu\n", out.UTF8String, (int)ok, (unsigned long)png.length);
    return ok ? 0 : 1;
}

static int runAboutDemo(int argc, char *argv[])
{
    if (argc < 5) { fprintf(stderr, "usage: aboutdemo <w> <h> <out>\n"); return 2; }
    CGFloat w = (CGFloat)atof(argv[2]);
    CGFloat h = (CGFloat)atof(argv[3]);
    NSString *out = [NSString stringWithUTF8String:argv[4]];
    OPAboutSheet *sheet = [[OPAboutSheet alloc] init];
    sheet.versionText = OPAppVersionDisplayString();
    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    win.rootViewController = sheet;
    [win makeKeyAndVisible];
    [sheet loadViewIfNeeded];
    [sheet.view layoutIfNeeded];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 2.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        [sheet.view drawViewHierarchyInRect:CGRectMake(0, 0, w, h) afterScreenUpdates:YES];
    }];
    NSData *png = UIImagePNGRepresentation(img);
    BOOL ok = [png writeToFile:out atomically:YES];
    printf("aboutdemo ok=%d bytes=%lu\n", (int)ok, (unsigned long)png.length);
    return ok ? 0 : 1;
}

static int runDetectDemo(int argc, char *argv[])
{
    if (argc < 7) {
        fprintf(stderr, "usage: OreUIPatcher detectdemo <w> <h> <scale> <out.png> <ipa> [patched]\n");
        return 2;
    }
    CGFloat w = (CGFloat)atof(argv[2]);
    CGFloat h = (CGFloat)atof(argv[3]);
    NSString *out = [NSString stringWithUTF8String:argv[5]];
    NSString *ipa = [NSString stringWithUTF8String:argv[6]];
    OPCLIDelegate *del = [[OPCLIDelegate alloc] init];
    OPEngine *eng = [[OPEngine alloc] init];
    eng.delegate = del;
    NSString *err = nil;
    NSDictionary *res = [eng inspectIPA:ipa error:&err];
    if (!res) {
        fprintf(stderr, "detectdemo inspect failed: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    OPDetectSheet *sheet = [[OPDetectSheet alloc] init];
    sheet.result = res;
    sheet.patched = (argc >= 8 && strcmp(argv[7], "patched") == 0) ? YES : [res[@"patched"] boolValue];

    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    win.rootViewController = sheet;
    [win makeKeyAndVisible];
    [sheet loadViewIfNeeded];
    sheet.view.frame = win.bounds;
    [sheet.view setNeedsLayout];
    [sheet.view layoutIfNeeded];
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.3]];
    [sheet.view layoutIfNeeded];

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = 2.0;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        UIGraphicsPushContext(cg);
        [win.layer renderInContext:cg];
        UIGraphicsPopContext();
    }];
    NSData *png = UIImagePNGRepresentation(img);
    BOOL ok = [png writeToFile:out atomically:YES];
    printf("detectdemo %s ok=%d bytes=%lu\n", out.UTF8String, (int)ok, (unsigned long)png.length);
    return ok ? 0 : 1;
}

static int runSnapshot(int argc, char *argv[])
{
    if (argc < 6) {
        fprintf(stderr, "usage: OreUIPatcher snapshot <w> <h> <scale> <out.png> [demo]\n");
        return 2;
    }
    CGFloat w = (CGFloat)atof(argv[2]);
    CGFloat h = (CGFloat)atof(argv[3]);
    CGFloat scale = (CGFloat)atof(argv[4]);
    NSString *out = [NSString stringWithUTF8String:argv[5]];
    if ([out isEqualToString:@"docs"]) {
        NSString *docs = OPDocumentsPath();
        out = [docs stringByAppendingPathComponent:@"snapshot.png"];
    }
    BOOL demo = (argc > 6 && strcmp(argv[6], "demo") == 0);

    OPViewController *vc = [[OPViewController alloc] init];
    if (demo) {
        NSInteger demoCount = 2;
        const char *countEnv = getenv("OP_DEMO_COUNT");
        if (countEnv && *countEnv) demoCount = MAX(1, atoi(countEnv));
        NSMutableArray<NSString *> *files = [NSMutableArray array];
        for (NSInteger i = 0; i < demoCount; i++) {
            if (i == demoCount - 1 && demoCount > 1) {
                [files addObject:@"Minecraft_1.21.0_No_oreui.ipa"];
            } else {
                [files addObject:[NSString stringWithFormat:@"Minecraft_1.26.%ld.ipa", (long)(70 - (i % 10))]];
            }
        }
        vc.demoFiles = files;
    }

    UINavigationController *nav = [[UINavigationController alloc] initWithRootViewController:vc];
    if (@available(iOS 11.0, *)) nav.navigationBar.prefersLargeTitles = YES;

    UIWindow *win = [[UIWindow alloc] initWithFrame:CGRectMake(0, 0, w, h)];
    win.rootViewController = nav;
    if (@available(iOS 13.0, *)) {
        if (getenv("OP_DARK")) win.overrideUserInterfaceStyle = UIUserInterfaceStyleDark;
        else if (getenv("OP_LIGHT")) win.overrideUserInterfaceStyle = UIUserInterfaceStyleLight;
    }
    UITraitCollection *previewTextTraits = nil;
    if (getenv("OP_TEXT_SIZE")) {
        NSString *size = [NSString stringWithUTF8String:getenv("OP_TEXT_SIZE")];
        UIContentSizeCategory cat = nil;
        if ([size isEqualToString:@"xl"]) cat = UIContentSizeCategoryExtraLarge;
        else if ([size isEqualToString:@"xxl"]) cat = UIContentSizeCategoryExtraExtraLarge;
        else if ([size isEqualToString:@"xxxl"]) cat = UIContentSizeCategoryExtraExtraExtraLarge;
        else if ([size isEqualToString:@"accessibility-xl"]) cat = UIContentSizeCategoryAccessibilityExtraLarge;
        else if ([size isEqualToString:@"accessibility-xxl"]) cat = UIContentSizeCategoryAccessibilityExtraExtraLarge;
        else if ([size isEqualToString:@"accessibility-xxxl"]) cat = UIContentSizeCategoryAccessibilityExtraExtraExtraLarge;
        UITraitCollection *tc =
            [UITraitCollection traitCollectionWithPreferredContentSizeCategory:cat ?: size];
        if (tc) {
            previewTextTraits = tc;
            [nav setOverrideTraitCollection:tc forChildViewController:vc];
        }
    }
    [win makeKeyAndVisible];
    [vc loadViewIfNeeded];
    [nav.view layoutIfNeeded];
    if (getenv("OP_PICK")) {
        [vc pickTapped];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.8]];
        UIViewController *presented = vc.presentedViewController;
        printf("picker: %s\n",
               presented ? NSStringFromClass(presented.class).UTF8String : "(none)");
    }
    if (getenv("OP_CREDITS")) { [vc toggleCreditsLinks]; }
    if (getenv("OP_SWIPE") && vc.rows.count > 0) {
        [vc.rows[0] openSwipeForPreview];
    }
    if (getenv("OP_TOGGLE_LOG")) {
        [vc toggleLog];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.8]];
    }
    if (getenv("OP_MODE")) {
        NSInteger m = atoi(getenv("OP_MODE"));
        if (m < 0 || m > OPShaderModeIndex) m = 0;
        vc.modeControl.selectedSegmentIndex = m;
        [vc modeChanged];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.8]];
    }
    if (getenv("OP_PACK")) {
        NSString *p = [NSString stringWithUTF8String:getenv("OP_PACK")];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            vc.shaderPackPath = p;
            [vc updateShaderPackRow];
        }
    }
    if (getenv("OP_IMPORT_PACK")) {
        NSString *p = [NSString stringWithUTF8String:getenv("OP_IMPORT_PACK")];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            [vc importShaderPackFromURL:[NSURL fileURLWithPath:p]];
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
        }
    }
    if (getenv("OP_SIMSTART")) {
        vc.busy = YES;
        vc.progress.hidden = NO;
        vc.progress.progress = 0.0f;
        [vc updateActionState];
        [vc appendLog:T(@"开始处理…")];
        NSString *name = vc.files.firstObject.lastPathComponent ?: @"Minecraft.ipa";
        [vc beginProgressTrackingWithContext:OPF(@"正在处理：%@", name) announcement:nil];
        vc.progressStartTime -= 12.0;   /* 预览：模拟已处理 12 秒 */
        [vc engineProgress:0.45f status:OPF(@"重写打包 %zu / %zu", (size_t)0, (size_t)35668)];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.35]];
        [vc updateProgressTime];
    }
    if (getenv("OP_DEMOPROGRESS")) {
        vc.progress.hidden = NO;
        vc.progress.progress = 0.45f;
        vc.statusLabel.text = T(@"分析 Mach-O…");
    }
    if (getenv("OP_SHARE")) {
        vc.statusLabel.text = @"完成：Minecraft_1.26.70_No_oreui.ipa";
        [vc setValue:@YES forKey:@"logExpanded"];
    }
    if (getenv("OP_SELECT")) {
        [vc toggleSelecting];
        if (vc.rows.count > 0) [vc rowTapped:vc.rows[0]];
        if (vc.rows.count > 1) [vc rowTapped:vc.rows[1]];
    }
    if (getenv("OP_SELECT_EXIT")) {
        [vc toggleSelecting];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.6]];
        [vc toggleSelecting];
    }
    if (getenv("OP_SELECT_FILE")) {
        NSString *p = [NSString stringWithUTF8String:getenv("OP_SELECT_FILE")];
        if ([[NSFileManager defaultManager] fileExistsAtPath:p]) {
            vc.selectedPath = p;
            [vc syncSelection];
            [vc updateActionState];
        }
    }
    if (getenv("OP_SINGLE_CLEAR")) {
        NSUInteger idx = [vc.files indexOfObject:vc.selectedPath ?: @""];
        if (idx != NSNotFound && idx < vc.rows.count) {
            [vc rowTapped:vc.rows[idx]];
            [[NSRunLoop currentRunLoop] runUntilDate:
                [NSDate dateWithTimeIntervalSinceNow:0.35]];
        }
    }
    if (getenv("OP_START")) {
        [vc startTapped];
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:180.0];
        while (vc.busy && [limit timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.8]];
    }
    if (getenv("OP_TOGGLE_MODERN_UI") && vc.modernUISwitch) {
        vc.modernUISwitch.on = !vc.modernUISwitch.on;
        [vc modernUIToggled];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
        UIViewController *root = nav.viewControllers.firstObject;
        if ([root isKindOfClass:[OPViewController class]]) {
            vc = (OPViewController *)root;
            if (previewTextTraits) {
                [nav setOverrideTraitCollection:previewTextTraits forChildViewController:vc];
            }
        }
        [nav.view layoutIfNeeded];
        printf("modern ui: %d\n", (int)OPModernUIEnabled());
    }
    if (getenv("OP_DETECT")) {
        [vc detectTapped];
        NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:20.0];
        while (vc.busy && [limit timeIntervalSinceNow] > 0) {
            [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode
                                     beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
        }
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.8]];
        UIViewController *presented = vc.presentedViewController;
        if ([presented isKindOfClass:[OPDetectSheet class]]) {
            OPDetectSheet *sheet = (OPDetectSheet *)presented;
            printf("detect sheet custom=%d canProcess=%d status=%s\n",
                   (int)sheet.customLayout, (int)sheet.canProcess,
                   (sheet.customStatus ?: @"").UTF8String);
            for (NSDictionary<NSString *, id> *section in sheet.customSections) {
                printf("  section: %s\n", ((NSString *)section[@"title"] ?: @"").UTF8String);
                for (NSString *line in section[@"lines"]) {
                    printf("    %s\n", line.UTF8String);
                }
            }
        } else {
            printf("detect presented=%s\n",
                   presented ? NSStringFromClass(presented.class).UTF8String : "(none)");
        }
    }
    if (getenv("OP_DOWNLOAD_URL")) {
        NSString *u = [NSString stringWithUTF8String:getenv("OP_DOWNLOAD_URL")];
        NSString *v = getenv("OP_DOWNLOAD_VERSION")
            ? [NSString stringWithUTF8String:getenv("OP_DOWNLOAD_VERSION")] : @"";
        NSString *sha = getenv("OP_DOWNLOAD_SHA256")
            ? [NSString stringWithUTF8String:getenv("OP_DOWNLOAD_SHA256")] : nil;
        [vc startUpdateDownload:u version:v digest:sha];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:3.0]];
    }
    if (getenv("OP_PRESENT_SHEET")) {
        NSString *which = [NSString stringWithUTF8String:getenv("OP_PRESENT_SHEET")];
        if ([which isEqualToString:@"bundle"]) [vc bundleIDTapped];
        else if ([which isEqualToString:@"compression"]) [vc compressionTapped];
        else if ([which isEqualToString:@"language"]) [vc languageTapped];
        else if ([which isEqualToString:@"clear"]) [vc clearDebugTapped];
        else if ([which isEqualToString:@"help"]) [vc showShareImportHelp];
        else if ([which isEqualToString:@"about"]) [vc showAbout];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:1.0]];
        UIViewController *presented = vc.presentedViewController;
        printf("presented sheet: %s\n",
               presented ? NSStringFromClass(presented.class).UTF8String : "(none)");
    }
    [nav.view setNeedsLayout];
    [nav.view layoutIfNeeded];
    if (getenv("OP_ABOUT")) {
        OPAboutSheet *sheet = [[OPAboutSheet alloc] init];
        sheet.versionText = OPAppVersionDisplayString();
        [nav addChildViewController:sheet];
        sheet.view.frame = CGRectMake(w * 0.18, h * 0.08, w * 0.64, h * 0.84);
        [nav.view addSubview:sheet.view];
        [sheet didMoveToParentViewController:nav];
        [sheet.view layoutIfNeeded];
        CGSize pref = sheet.preferredContentSize;
        if (pref.width > 0.0 && pref.height > 0.0) {
            sheet.view.frame = CGRectMake((w - pref.width) / 2.0, (h - pref.height) / 2.0,
                                          pref.width, pref.height);
            [sheet.view layoutIfNeeded];
        }
    }
    if (getenv("OP_HELP")) {
        OPShareImportSheet *sheet = [[OPShareImportSheet alloc] init];
        [nav addChildViewController:sheet];
        sheet.view.frame = CGRectMake(w * 0.18, h * 0.08, w * 0.64, h * 0.84);
        [nav.view addSubview:sheet.view];
        [sheet didMoveToParentViewController:nav];
        [sheet.view layoutIfNeeded];
        CGSize pref = sheet.preferredContentSize;
        if (pref.width > 0.0 && pref.height > 0.0) {
            sheet.view.frame = CGRectMake((w - pref.width) / 2.0, (h - pref.height) / 2.0,
                                          pref.width, pref.height);
            [sheet.view layoutIfNeeded];
        }
    }
    if (getenv("OP_CHOICE_SHEET")) {
        const char *which = getenv("OP_CHOICE_SHEET");
        BOOL bundle = strcmp(which, "bundle") == 0;
        BOOL language = strcmp(which, "language") == 0;
        if (bundle) {
            const char *historyEnv = getenv("OP_CHOICE_HISTORY");
            if (historyEnv && *historyEnv) {
                NSArray *history = [[NSString stringWithUTF8String:historyEnv] componentsSeparatedByString:@","];
                [[NSUserDefaults standardUserDefaults] setObject:history forKey:@"OPBundleIDHistory"];
            }
        }
        OPChoiceSheet *sheet = bundle ? [vc bundleIDSheet]
            : (language ? [vc languageSheet] : [vc compressionSheet]);
        [nav addChildViewController:sheet];
        if (previewTextTraits) [nav setOverrideTraitCollection:previewTextTraits forChildViewController:sheet];
        sheet.view.frame = CGRectMake(w * 0.18, h * 0.08, w * 0.64, h * 0.84);
        [nav.view addSubview:sheet.view];
        [sheet didMoveToParentViewController:nav];
        [sheet.view layoutIfNeeded];
        CGSize pref = sheet.preferredContentSize;
        if (pref.width > 0.0 && pref.height > 0.0) {
            sheet.view.frame = CGRectMake((w - pref.width) / 2.0, (h - pref.height) / 2.0,
                                          pref.width, pref.height);
            [sheet.view layoutIfNeeded];
        }
    }
    if (getenv("OP_CONFIRM_SHEET")) {
        OPConfirmSheet *sheet = [vc clearLogSheet];
        [nav addChildViewController:sheet];
        if (previewTextTraits) [nav setOverrideTraitCollection:previewTextTraits forChildViewController:sheet];
        sheet.view.frame = nav.view.bounds;
        [nav.view addSubview:sheet.view];
        [sheet didMoveToParentViewController:nav];
        [sheet.view setNeedsLayout];
        [sheet.view layoutIfNeeded];
    }
    if (getenv("OP_ROWMENU") && vc.rows.count > 0) {
        [vc presentRowMenuForPath:vc.files[0] row:vc.rows[0]];
        [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.7]];
    }
    [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.7]];
    [nav.view layoutIfNeeded];

    UIGraphicsImageRendererFormat *fmt = [UIGraphicsImageRendererFormat defaultFormat];
    fmt.scale = scale;
    fmt.opaque = YES;
    UIGraphicsImageRenderer *r = [[UIGraphicsImageRenderer alloc] initWithSize:CGSizeMake(w, h) format:fmt];
    UIImage *img = [r imageWithActions:^(UIGraphicsImageRendererContext *ctx) {
        CGContextRef cg = ctx.CGContext;
        UIGraphicsPushContext(cg);
        if (getenv("OP_DRAW_HIERARCHY")) {
            [win drawViewHierarchyInRect:win.bounds afterScreenUpdates:YES];
        } else {
            [win.layer renderInContext:cg];
        }
        UIGraphicsPopContext();
    }];
    NSData *png = UIImagePNGRepresentation(img);
    if (!png) { fprintf(stderr, "render failed\n"); return 1; }
    if (getenv("OP_SNAPSHOT_STDOUT")) {
        /* 沙盒内无法写文件时，测试脚本可以通过 stdout 取回截图 */
        printf("SNAPSHOT_BASE64:%s\n", [png base64EncodedStringWithOptions:0].UTF8String);
        return 0;
    }
    NSError *werr = nil;
    BOOL ok = [png writeToFile:out options:NSDataWritingAtomic error:&werr];
    NSLog(@"snapshot %@ bytes=%lu ok=%d err=%@", out, (unsigned long)png.length, (int)ok, werr);
    return ok ? 0 : 1;
}

static int runImportTest(const char *srcPath)
{
    NSString *src = [NSString stringWithUTF8String:srcPath];
    NSString *docs = OPDocumentsPath();
    NSFileManager *fm = [NSFileManager defaultManager];
    for (NSString *n in [fm contentsOfDirectoryAtPath:docs error:NULL]) {
        if ([n.pathExtension isEqualToString:@"ipa"]) [fm removeItemAtPath:[docs stringByAppendingPathComponent:n] error:NULL];
    }
    OPAppDelegate *delegate = [[OPAppDelegate alloc] init];
    [delegate importURL:[NSURL fileURLWithPath:src]];
    [delegate importURL:[NSURL fileURLWithPath:src]];   /* 模拟重复投递 */
    /* 复制已改为后台执行，这里等它落地 */
    NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:8.0];
    NSArray *left = @[];
    while ([limit timeIntervalSinceNow] > 0) {
        left = [[fm contentsOfDirectoryAtPath:docs error:NULL]
                filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH %@", @".ipa"]];
        if (left.count > 0) break;
        [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.2]];
    }
    left = [[fm contentsOfDirectoryAtPath:docs error:NULL]
                     filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"SELF ENDSWITH %@", @".ipa"]];
    printf("Documents 里剩余 %lu 个 IPA：%s\n", (unsigned long)left.count,
           [[left componentsJoinedByString:@", "] UTF8String]);
    return left.count == 1 ? 0 : 1;
}

static int runDebugTest(void)
{
    OPDebugSetEnabled(YES);
    OPDebug(@"test line 1");
    OPDebugEng(@"test engine line %d", 42);
    OPDebugUI(@"test ui line");
    OPDebugWarn(@"test warn");
    OPDebugErr(@"test error");
    printf("log path: %s\n", OPDebugPath().UTF8String);
    NSString *body = [NSString stringWithContentsOfFile:OPDebugPath() encoding:NSUTF8StringEncoding error:NULL];
    printf("---- content ----\n%s\n", (body ?: @"(nil)").UTF8String);
    return body.length > 0 ? 0 : 1;
}

static int runSelfTest(void)
{
    OPFileRow *row = [[OPFileRow alloc] initWithFrame:CGRectMake(0, 0, 320, 60)];
    row.titleLabel.text = @"test.ipa";
    row.subLabel.text = @"700 MB";
    row.translatesAutoresizingMaskIntoConstraints = YES;
    row.frame = CGRectMake(0, 0, 320, 60);
    [row layoutIfNeeded];
    printf("row bounds: %.0fx%.0f, subviews %lu\n",
           row.bounds.size.width, row.bounds.size.height, (unsigned long)row.subviews.count);

    CGFloat xs[3] = {10, 160, 300};
    const char *names[3] = {"left", "middle", "right-edge"};
    int failures = 0;
    for (int i = 0; i < 3; i++) {
        UIView *hit = [row hitTest:CGPointMake(xs[i], 30) withEvent:nil];
        BOOL ok = (hit == row);
        if (!ok) failures++;
        printf("closed %-10s -> %s  %s\n", names[i], NSStringFromClass([hit class]).UTF8String,
               ok ? "OK" : "FAIL(expected row)");
    }

    [row openSwipeForPreview];
    UIView *hit = [row hitTest:CGPointMake(300, 30) withEvent:nil];
    BOOL ok = [hit isKindOfClass:[UIButton class]];
    if (!ok) failures++;
    printf("open   right-edge -> %s  %s\n", NSStringFromClass([hit class]).UTF8String,
           ok ? "OK(delete button)" : "FAIL(expected button)");

    [row closeSwipeAnimated:NO];
    [row setSelectionCircleStyle:NO];
    [row setSelectedState:YES animated:NO];
    [row openSwipeForPreview];
    [row closeSwipeAnimated:NO];
    if (OPModernUIEnabled()) {
        if (!row.checkLabel.hidden) {
            failures++;
            printf("radio swipe-close -> legacy indicator visible  FAIL\n");
        } else {
            printf("radio swipe-close -> legacy indicator hidden  OK\n");
        }
    }

    OPChoiceItem *choiceItem = [[OPChoiceItem alloc] init];
    choiceItem.title = @"selected";
    choiceItem.selected = YES;
    OPChoiceRow *choiceRow = [[OPChoiceRow alloc] initWithItem:choiceItem];
    choiceRow.translatesAutoresizingMaskIntoConstraints = YES;
    choiceRow.frame = CGRectMake(0, 0, 320, 60);
    [choiceRow layoutIfNeeded];
    UIView *choiceHit = [choiceRow hitTest:CGPointMake(160, 30) withEvent:nil];
    BOOL choiceOK = (choiceHit == choiceRow);
    if (!choiceOK) failures++;
    printf("choice selected-middle -> %s  %s\n", NSStringFromClass([choiceHit class]).UTF8String,
           choiceOK ? "OK" : "FAIL(expected row)");

    printf(failures ? "SELFTEST FAILED (%d)\n" : "SELFTEST OK\n", failures);
    return failures ? 1 : 0;
}

static int runCLI(const char *inPath, const char *outPath, int inject)
{
    NSString *src = [NSString stringWithUTF8String:inPath];
    NSString *dest = [NSString stringWithUTF8String:outPath];
    struct stat entry;
    if (!src.length || !dest.length || lstat(outPath, &entry) == 0 || errno != ENOENT) {
        fprintf(stderr, "FAILED: invalid path or destination already exists\n");
        return 1;
    }
    OPCLIDelegate *del = [[OPCLIDelegate alloc] init];
    OPEngine *eng = [[OPEngine alloc] init];
    eng.cliDestination = dest;
    eng.delegate = del;
    const char *levelEnv = getenv("OP_COMPRESSION_LEVEL");
    if (levelEnv && *levelEnv) eng.compressionLevel = atoi(levelEnv);
    const char *cancelEnv = getenv("OP_CANCEL_AFTER_MS");
    if (cancelEnv && atoi(cancelEnv) > 0) {
        int ms = atoi(cancelEnv);
        dispatch_after(dispatch_time(DISPATCH_TIME_NOW, (int64_t)ms * NSEC_PER_MSEC),
                       dispatch_get_global_queue(QOS_CLASS_UTILITY, 0), ^{
            OPCancelRequest();
        });
    }
    NSString *err = nil;
    BOOL shaderOnly = getenv("OP_SHADER_ONLY") != NULL;
    NSArray<NSString *> *dylibs = shaderOnly
        ? OPHynisLoaderPaths()
        : (inject ? OPDylibPaths() : @[]);
    const char *bidEnv = getenv("OP_BUNDLE_ID");
    NSString *bundleID = (bidEnv && *bidEnv) ? [NSString stringWithUTF8String:bidEnv] : nil;
    NSString *out = shaderOnly
        ? [eng patchIPA:src dylibs:dylibs bundleID:bundleID removeOreUI:NO error:&err]
        : [eng patchIPA:src dylibs:dylibs bundleID:bundleID error:&err];
    if (!out) {
        fprintf(stderr, "FAILED: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    fprintf(stderr, "OK -> %s\n", outPath);
    return 0;
}

static int runShaderInfo(const char *ipaPath)
{
    NSString *err = nil;
    OPShaderTarget *target = [OPVersionResolver resolveIPA:[NSString stringWithUTF8String:ipaPath]
                                                     error:&err];
    if (!target) {
        fprintf(stderr, "FAILED: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    printf("bundle=%s\nversion=%s\nbuild=%s\nrenderdragon=%d\nmaterialVersion=%llu\nmaterialIteration=%d\nmaterialCount=%lu\n",
           target.bundleID.UTF8String, target.shortVersion.UTF8String,
           target.buildVersion.UTF8String, (int)target.renderDragon,
           (unsigned long long)target.materialVersion,
           target.materialFormatIteration,
           (unsigned long)target.materialCount);
    return 0;
}

static int runShaderCheck(const char *ipaPath, const char *packPath)
{
    NSString *err = nil;
    OPShaderTarget *target = [OPVersionResolver resolveIPA:[NSString stringWithUTF8String:ipaPath]
                                                     error:&err];
    if (!target) {
        fprintf(stderr, "FAILED target: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    OPShaderPackReport *report = [OPShaderPackageValidator
        validatePack:[NSString stringWithUTF8String:packPath]
        targetMaterialVersion:target.materialVersion
        targetFormatIteration:target.materialFormatIteration error:&err];
    if (!report) {
        fprintf(stderr, "FAILED pack: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    printf("target=%s material=v%llu\ntarget.renderdragon=%d\npack.ok=%d\nmanifest=%d renderer=%d\n"
           "materials=%lu metal=%lu androidOnly=%lu mismatch=%lu encrypted=%lu convertible=%lu needsConversion=%d\n"
           "pack.versions=%s\n",
           target.shortVersion.UTF8String, (unsigned long long)target.materialVersion,
           (int)target.renderDragon, (int)report.ok,
           (int)report.manifestOK, (int)report.rendererOK,
           (unsigned long)report.materialCount, (unsigned long)report.metalMaterialCount,
           (unsigned long)report.androidOnlyMaterialCount,
           (unsigned long)report.versionMismatchCount,
           (unsigned long)report.encryptedMaterialCount,
           (unsigned long)report.convertibleMaterialCount,
           (int)report.requiresConversion,
           report.summary.UTF8String);
    if (report.failureMessage.length) printf("failure=%s\n", report.failureMessage.UTF8String);
    for (NSString *w in report.warnings) printf("warning=%s\n", w.UTF8String);
    return report.ok ? 0 : 1;
}

static int runShaderExport(const char *ipaPath, const char *packPath, const char *outDir)
{
    NSString *err = nil;
    OPShaderTarget *target = [OPVersionResolver resolveIPA:[NSString stringWithUTF8String:ipaPath]
                                                     error:&err];
    if (!target) {
        fprintf(stderr, "FAILED target: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    OPShaderPackReport *report = [OPShaderPackageValidator
        validatePack:[NSString stringWithUTF8String:packPath]
        targetMaterialVersion:target.materialVersion
        targetFormatIteration:target.materialFormatIteration error:&err];
    if (!report) {
        fprintf(stderr, "FAILED pack: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    printf("pack.ok=%d convertible=%lu needsConversion=%d\n",
           (int)report.ok, (unsigned long)report.convertibleMaterialCount,
           (int)report.requiresConversion);
    if (!report.ok) {
        fprintf(stderr, "FAILED pack: %s\n", (report.failureMessage ?: @"unknown").UTF8String);
        return 1;
    }
    BOOL exportCancelled = NO;
    OPShaderExportResult *result = [OPShaderPackageValidator
        exportPack:[NSString stringWithUTF8String:packPath]
        toDirectory:[NSString stringWithUTF8String:outDir]
        targetVersion:target.shortVersion
        targetMaterialVersion:target.materialVersion
        targetFormatIteration:target.materialFormatIteration
        cancelled:OPCancelRequested
        wasCancelled:&exportCancelled
        error:&err];
    if (!result) {
        fprintf(stderr, "FAILED export: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    printf("export=%s\nconverted=%lu\n", result.path.UTF8String,
           (unsigned long)result.convertedMaterialCount);
    return 0;
}

static int runShaderWrapperTest(const char *archivePath, const char *outDir, int index)
{
    NSString *err = nil;
    NSArray<NSDictionary<NSString *, id> *> *all =
        [OPShaderPackageValidator nestedPacksInWrapper:[NSString stringWithUTF8String:archivePath]
                                                error:&err];
    if (all.count == 0) {
        fprintf(stderr, "no nested packs: %s\n", (err ?: @"(none)").UTF8String);
        return 1;
    }
    NSMutableArray<NSDictionary<NSString *, id> *> *ios = [NSMutableArray array];
    for (NSDictionary<NSString *, id> *candidate in all) {
        NSString *name = candidate[@"name"];
        printf("candidate: %s\n", name.UTF8String);
        if ([name localizedCaseInsensitiveContainsString:@"ios"] ||
            [name localizedCaseInsensitiveContainsString:@"hynis"]) {
            [ios addObject:candidate];
        }
    }
    NSArray<NSDictionary<NSString *, id> *> *choices = ios.count ? ios : all;
    if (index < 0 || (NSUInteger)index >= choices.count) {
        fprintf(stderr, "bad index %d (choices=%lu)\n", index, (unsigned long)choices.count);
        return 1;
    }
    NSString *entry = choices[(NSUInteger)index][@"name"];
    NSString *dest = [[NSString stringWithUTF8String:outDir]
        stringByAppendingPathComponent:[NSString stringWithFormat:@"wrapper_inner_%d.mcpack", index]];
    NSString *out = [OPShaderPackageValidator extractNestedPack:[NSString stringWithUTF8String:archivePath]
                                                          entry:entry toPath:dest error:&err];
    if (!out) {
        fprintf(stderr, "extract failed: %s\n", (err ?: @"unknown").UTF8String);
        return 1;
    }
    printf("extracted=%s\nentry=%s\n", out.UTF8String, entry.UTF8String);
    return 0;
}

int main(int argc, char *argv[])
{
    @autoreleasepool {
        gOPCLI = (argc > 1);
        if (getenv("OP_BOOT")) {
            fprintf(stderr, "boot: start\n"); fflush(stderr);
            OPAppDelegate *d = [[OPAppDelegate alloc] init];
            fprintf(stderr, "boot: delegate\n"); fflush(stderr);
            BOOL ok = [d application:[UIApplication sharedApplication]
        didFinishLaunchingWithOptions:@{}];
            fprintf(stderr, "boot: didFinishLaunching=%d\n", (int)ok); fflush(stderr);
            [[NSRunLoop currentRunLoop] runUntilDate:[NSDate dateWithTimeIntervalSinceNow:0.5]];
            fprintf(stderr, "boot: runloop ok\n"); fflush(stderr);
            return 0;
        }
        if (getenv("OP_DEBUG")) {
            gOPDebugStart = CFAbsoluteTimeGetCurrent();
            OPDebugSetEnabled(YES);
        }
        if (argc >= 4 && strcmp(argv[1], "patch") == 0) {
            int inject = (argc >= 5 && strcmp(argv[4], "--inject") == 0) ? 1 : 0;
            return runCLI(argv[2], argv[3], inject);
        }
        if (argc >= 2 && strcmp(argv[1], "snapshot") == 0) {
            return runSnapshot(argc, argv);
        }
        if (argc >= 3 && strcmp(argv[1], "locate") == 0) {
            return runLocate(argv[2]);
        }
        if (argc >= 3 && strcmp(argv[1], "inspect") == 0) {
            return runInspect(argv[2]);
        }
        if (argc >= 3 && strcmp(argv[1], "shaderinfo") == 0) {
            return runShaderInfo(argv[2]);
        }
        if (argc >= 4 && strcmp(argv[1], "shadercheck") == 0) {
            return runShaderCheck(argv[2], argv[3]);
        }
        if (argc >= 5 && strcmp(argv[1], "shaderexport") == 0) {
            return runShaderExport(argv[2], argv[3], argv[4]);
        }
        if (argc >= 4 && strcmp(argv[1], "shaderwrappertest") == 0) {
            return runShaderWrapperTest(argv[2], argv[3], argc >= 5 ? atoi(argv[4]) : 0);
        }
        if (argc >= 2 && strcmp(argv[1], "trollstorecheck") == 0) {
            return runTrollStoreCheck();
        }
        if (argc >= 2 && strcmp(argv[1], "updateparsetest") == 0) {
            return runUpdateParseTest();
        }
        if (argc >= 2 && strcmp(argv[1], "settingsmigrationtest") == 0) {
            return runSettingsMigrationTest();
        }
        if (argc >= 4 && strcmp(argv[1], "downloadtest") == 0) {
            return runDownloadTest(argv[2], argv[3]);
        }
        if (argc >= 4 && strcmp(argv[1], "updateflowtest") == 0) {
            return runUpdateFlowTest(argv[2], argv[3]);
        }
        if (argc >= 3 && strcmp(argv[1], "tsurltest") == 0) {
            return runTrollStoreURLTest(argv[2]);
        }
        if (argc >= 3 && strcmp(argv[1], "importtest") == 0) {
            return runImportTest(argv[2]);
        }
        if (argc >= 2 && strcmp(argv[1], "debugtest") == 0) {
            return runDebugTest();
        }
        if (argc >= 2 && strcmp(argv[1], "selftest") == 0) {
            return runSelfTest();
        }
        if (argc >= 5 && strcmp(argv[1], "aboutdemo") == 0) {
            return runAboutDemo(argc, argv);
        }
        if (argc >= 7 && strcmp(argv[1], "updatedemo") == 0) {
            return runUpdateDemo(argc, argv);
        }
        if (argc >= 7 && strcmp(argv[1], "detectdemo") == 0) {
            return runDetectDemo(argc, argv);
        }
        if (argc >= 2 && strcmp(argv[1], "updatecheck") == 0) {
            NSString *cur = [[[NSBundle mainBundle] infoDictionary] objectForKey:@"CFBundleShortVersionString"] ?: @"0";
            __block BOOL done = NO;
            NSMutableURLRequest *req = [NSMutableURLRequest requestWithURL:[NSURL URLWithString:OP_LATEST_API]];
            [req setValue:@"application/vnd.github+json" forHTTPHeaderField:@"Accept"];
            [[[NSURLSession sharedSession] dataTaskWithRequest:req completionHandler:^(NSData *data, NSURLResponse *resp, NSError *err) {
                if (err || !data) { fprintf(stderr, "fetch failed: %s\n", err.localizedDescription.UTF8String); done = YES; return; }
                NSDictionary *j = [NSJSONSerialization JSONObjectWithData:data options:0 error:NULL];
                NSString *tag = nil;
                NSString *body = @"";
                NSString *dl = nil;
                NSString *digest = nil;
                if (!OPParseLatestRelease(j, &tag, &body, &dl, &digest)) {
                    fprintf(stderr, "invalid release payload\n");
                    done = YES;
                    return;
                }
                printf("current=%s latest=%s newer=%d\n", cur.UTF8String, tag.UTF8String,
                       (int)OPVersionIsNewer(tag, cur));
                printf("download=%s\n", dl.length ? dl.UTF8String : "(none)");
                printf("digest=%s\n", digest.length ? digest.UTF8String : "(none)");
                NSString *notes = OPPlainReleaseNotes(body);
                printf("notes(%lu)=%.120s\n", (unsigned long)notes.length, notes.UTF8String);
                done = YES;
            }] resume];
            NSDate *limit = [NSDate dateWithTimeIntervalSinceNow:20];
            while (!done && [limit timeIntervalSinceNow] > 0) {
                [[NSRunLoop currentRunLoop] runMode:NSDefaultRunLoopMode beforeDate:[NSDate dateWithTimeIntervalSinceNow:0.1]];
            }
            return done ? 0 : 1;
        }
        if (argc >= 4 && strcmp(argv[1], "iconsfrom") == 0) {
            return runIconsFrom(argv[2], argv[3]);
        }
        if (argc >= 3 && strcmp(argv[1], "icon") == 0) {
            return runIcon(argc, argv);
        }
        return UIApplicationMain(argc, argv, nil, NSStringFromClass([OPAppDelegate class]));
    }
}
