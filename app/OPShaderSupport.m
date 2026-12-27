#import "OPShaderSupport.h"

#include "material_probe.h"
#include "zipipa.h"

#include <limits.h>
#include <stdint.h>
#include <string.h>

static const NSUInteger OPInfoPlistMaxBytes = 8u * 1024u * 1024u;
static const NSUInteger OPMaterialMaxBytes = 128u * 1024u * 1024u;

static void OPSetError(NSString * _Nullable * _Nullable errorOut, NSString *message)
{
    if (errorOut) *errorOut = message;
}

static NSData * _Nullable OPReadZipEntry(zip_reader *zr, size_t idx,
                                         NSUInteger maxBytes,
                                         NSString * _Nullable * _Nullable errorOut)
{
    uint64_t usize = zr->ents[idx].usize;
    if (usize > (uint64_t)maxBytes) {
        OPSetError(errorOut, [NSString stringWithFormat:@"entry 过大（%llu 字节）",
                              (unsigned long long)usize]);
        return nil;
    }
    if (usize == 0) return [NSData data];
    NSMutableData *data = [NSMutableData dataWithLength:(NSUInteger)usize];
    if (!data) {
        OPSetError(errorOut, @"内存不足");
        return nil;
    }
    char err[256] = {0};
    if (zip_peek(zr, idx, 0, data.mutableBytes, (size_t)usize, err, sizeof(err)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"读取 entry 失败：%s", err]);
        return nil;
    }
    return data;
}

static NSData * _Nullable OPReadZipEntryPrefix(zip_reader *zr, size_t idx,
                                               size_t maxBytes,
                                               NSString * _Nullable * _Nullable errorOut)
{
    uint64_t usize = zr->ents[idx].usize;
    size_t want = (usize < (uint64_t)maxBytes) ? (size_t)usize : maxBytes;
    if (want == 0) return [NSData data];
    NSMutableData *data = [NSMutableData dataWithLength:want];
    if (!data) {
        OPSetError(errorOut, @"内存不足");
        return nil;
    }
    char err[256] = {0};
    if (zip_peek(zr, idx, 0, data.mutableBytes, want, err, sizeof(err)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"读取 entry 失败：%s", err]);
        return nil;
    }
    return data;
}

static BOOL OPHasPrefix(const char *name, NSString *prefix)
{
    const char *p = prefix.UTF8String;
    size_t n = strlen(p);
    return strncmp(name, p, n) == 0;
}

static BOOL OPIsRendererPath(const char *name)
{
    if (strncmp(name, "renderer/", 9) == 0) return YES;
    if (strncmp(name, "subpacks/", 9) == 0 && strstr(name, "/renderer/") != NULL) return YES;
    return NO;
}

static NSString *OPMaterialVersionList(NSArray<NSNumber *> *versions)
{
    NSMutableArray<NSString *> *parts = [NSMutableArray arrayWithCapacity:versions.count];
    for (NSNumber *v in versions) [parts addObject:[NSString stringWithFormat:@"v%@", v]];
    return [parts componentsJoinedByString:@", "];
}

@implementation OPShaderTarget
@end

@implementation OPVersionResolver

+ (nullable OPShaderTarget *)resolveIPA:(NSString *)ipaPath
                                  error:(NSString * _Nullable * _Nullable)errorOut
{
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    char zerr[512] = {0};
    if (zip_open(&zr, ipaPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 IPA/ZIP：%s", zerr]);
        return nil;
    }

    long plistIdx = -1;
    for (size_t i = 0; i < zr.n; i++) {
        const char *n = zr.ents[i].name;
        size_t l = strlen(n);
        if (l > 15 && strncmp(n, "Payload/", 8) == 0 &&
            strcmp(n + l - 15, ".app/Info.plist") == 0) {
            plistIdx = (long)i;
            break;
        }
    }
    if (plistIdx < 0) {
        zip_close(&zr);
        OPSetError(errorOut, @"这个包里找不到 Payload/*.app/Info.plist");
        return nil;
    }

    NSString *plistName = [NSString stringWithUTF8String:zr.ents[plistIdx].name];
    NSString *appDir = [plistName stringByDeletingLastPathComponent];

    NSData *plistData = OPReadZipEntry(&zr, (size_t)plistIdx, OPInfoPlistMaxBytes, errorOut);
    if (!plistData) { zip_close(&zr); return nil; }
    id parsed = [NSPropertyListSerialization propertyListWithData:plistData
                                                          options:0
                                                           format:NULL
                                                            error:NULL];
    if (![parsed isKindOfClass:[NSDictionary class]]) {
        zip_close(&zr);
        OPSetError(errorOut, @"Info.plist 解析失败");
        return nil;
    }
    NSDictionary *info = (NSDictionary *)parsed;
    NSString *bundleID = [info[@"CFBundleIdentifier"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleIdentifier"] : @"";
    NSString *shortVersion = [info[@"CFBundleShortVersionString"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleShortVersionString"] : @"";
    NSString *buildVersion = [info[@"CFBundleVersion"] isKindOfClass:[NSString class]]
        ? info[@"CFBundleVersion"] : @"";

    NSString *rendererPrefix = [appDir stringByAppendingString:@"/data/renderer/"];
    NSString *materialsPrefix = [appDir stringByAppendingString:@"/data/renderer/materials/"];
    NSString *sampleName = nil;
    size_t sampleIdx = 0;
    uint64_t sampleSize = UINT64_MAX;
    NSUInteger materialCount = 0;
    BOOL hasRenderer = NO;

    for (size_t i = 0; i < zr.n; i++) {
        const char *name = zr.ents[i].name;
        if (OPHasPrefix(name, rendererPrefix)) hasRenderer = YES;
        NSString *nsName = [NSString stringWithUTF8String:name];
        if ([nsName hasPrefix:materialsPrefix] && [nsName hasSuffix:@".material.bin"]) {
            materialCount++;
            uint64_t sz = zr.ents[i].usize;
            if (sz > 0 && sz < sampleSize) {
                sampleSize = sz;
                sampleIdx = i;
                sampleName = nsName.lastPathComponent;
            }
        }
    }

    OPShaderTarget *target = [[OPShaderTarget alloc] init];
    target.bundleID = bundleID;
    target.shortVersion = shortVersion;
    target.buildVersion = buildVersion;
    target.materialCount = materialCount;
    target.renderDragon = hasRenderer;

    if (materialCount > 0) {
        NSData *prefix = OPReadZipEntryPrefix(&zr, sampleIdx, 1024, errorOut);
        if (!prefix) {
            zip_close(&zr);
            return nil;
        }
        OPMaterialProbeResult probe;
        char perr[256] = {0};
        if (op_material_probe(prefix.bytes, prefix.length, &probe, perr, sizeof(perr)) == 0) {
            target.materialVersion = probe.version;
        } else {
            zip_close(&zr);
            OPSetError(errorOut, [NSString stringWithFormat:@"目标 material 样例（%@）解析失败：%s",
                                  sampleName ?: @"?", perr]);
            return nil;
        }
    }

    zip_close(&zr);
    if (materialCount == 0) {
        OPSetError(errorOut, @"未找到内置 data/renderer/materials/*.material.bin，无法确认 RenderDragon 目标格式");
        return nil;
    }
    return target;
}

@end

@implementation OPShaderPackReport
@end

@implementation OPShaderPackageValidator

+ (nullable OPShaderPackReport *)validatePack:(NSString *)packPath
                         targetMaterialVersion:(uint64_t)targetMaterialVersion
                                         error:(NSString * _Nullable * _Nullable)errorOut
{
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    char zerr[512] = {0};
    if (zip_open(&zr, packPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 mcpack/zip：%s", zerr]);
        return nil;
    }

    long manifestIdx = zip_find(&zr, "manifest.json");
    if (manifestIdx < 0) {
        zip_close(&zr);
        OPSetError(errorOut, @"光影包根目录没有 manifest.json（不支持外面再套一层文件夹的包）");
        return nil;
    }

    NSData *manifestData = OPReadZipEntry(&zr, (size_t)manifestIdx, 4u * 1024u * 1024u, errorOut);
    if (!manifestData) { zip_close(&zr); return nil; }

    id manifest = [NSJSONSerialization JSONObjectWithData:manifestData options:0 error:NULL];
    BOOL nonUTF8Manifest = NO;
    if (!manifest) {
        NSString *text = [[NSString alloc] initWithData:manifestData
                                               encoding:NSWindowsCP1252StringEncoding];
        NSData *converted = text ? [text dataUsingEncoding:NSUTF8StringEncoding] : nil;
        if (converted) {
            manifest = [NSJSONSerialization JSONObjectWithData:converted options:0 error:NULL];
            nonUTF8Manifest = (manifest != nil);
        }
    }
    if (![manifest isKindOfClass:[NSDictionary class]]) {
        zip_close(&zr);
        OPSetError(errorOut, @"manifest.json 不是有效的 JSON");
        return nil;
    }
    NSDictionary *manifestDict = (NSDictionary *)manifest;
    NSDictionary *header = [manifestDict[@"header"] isKindOfClass:[NSDictionary class]]
        ? manifestDict[@"header"] : nil;
    NSString *uuid = [header[@"uuid"] isKindOfClass:[NSString class]]
        ? header[@"uuid"] : nil;
    if (uuid.length == 0) {
        zip_close(&zr);
        OPSetError(errorOut, @"manifest.json 缺少 header.uuid");
        return nil;
    }

    BOOL rendererOK = NO;
    NSUInteger materialCount = 0;
    NSMutableArray<NSNumber *> *materialIndices = [NSMutableArray array];
    for (size_t i = 0; i < zr.n; i++) {
        const char *name = zr.ents[i].name;
        if (OPIsRendererPath(name)) rendererOK = YES;
        if (!OPIsRendererPath(name)) continue;
        size_t l = strlen(name);
        if (l > 13 && strcmp(name + l - 13, ".material.bin") == 0) {
            materialCount++;
            [materialIndices addObject:@(i)];
        }
    }
    if (!rendererOK) {
        zip_close(&zr);
        OPSetError(errorOut, @"光影包缺少 renderer/ 或 subpacks/*/renderer/ 目录");
        return nil;
    }
    if (materialCount == 0) {
        zip_close(&zr);
        OPSetError(errorOut, @"renderer 目录中没有 .material.bin");
        return nil;
    }

    OPShaderPackReport *report = [[OPShaderPackReport alloc] init];
    report.targetMaterialVersion = targetMaterialVersion;
    report.manifestOK = YES;
    report.rendererOK = YES;
    report.materialCount = materialCount;
    NSMutableSet<NSNumber *> *versionSet = [NSMutableSet set];
    NSMutableArray<NSString *> *warnings = [NSMutableArray array];
    if (nonUTF8Manifest) {
        [warnings addObject:@"manifest.json 不是 UTF-8（HynisLoader 可回退 Windows-1252，但请确认游戏能正常导入）"];
    }

    NSUInteger metal = 0;
    NSUInteger androidOnly = 0;
    NSUInteger mismatch = 0;
    NSUInteger encrypted = 0;
    NSString *firstReadError = nil;
    for (NSNumber *boxedIndex in materialIndices) {
        size_t idx = [boxedIndex unsignedIntegerValue];
        NSString *entryName = [NSString stringWithUTF8String:zr.ents[idx].name];
        NSData *data = OPReadZipEntry(&zr, idx, OPMaterialMaxBytes, NULL);
        if (!data) {
            firstReadError = [NSString stringWithFormat:@"无法读取 %@", entryName];
            break;
        }
        OPMaterialProbeResult probe;
        char perr[256] = {0};
        if (op_material_probe(data.bytes, data.length, &probe, perr, sizeof(perr)) != 0) {
            firstReadError = [NSString stringWithFormat:@"%@ 解析失败：%s", entryName, perr];
            break;
        }
        [versionSet addObject:@(probe.version)];
        if (probe.metal_count > 0) metal++;
        if (probe.metal_count == 0 && probe.android_count > 0) androidOnly++;
        if (probe.encrypted) encrypted++;
        if (targetMaterialVersion != 0 && probe.version != targetMaterialVersion) mismatch++;
    }

    zip_close(&zr);
    if (firstReadError) {
        OPSetError(errorOut, firstReadError);
        return nil;
    }

    report.metalMaterialCount = metal;
    report.androidOnlyMaterialCount = androidOnly;
    report.versionMismatchCount = mismatch;
    report.encryptedMaterialCount = encrypted;
    report.materialVersions = [[versionSet allObjects]
        sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            return [a compare:b];
        }];
    report.mixedMetal = (metal > 0 && metal < materialCount);

    if (metal == 0) {
        report.ok = NO;
        report.failureMessage = @"未检测到 iOS Metal 着色器，疑似 Android GLSL/ESSL 专用光影包";
    } else if (mismatch > 0) {
        report.ok = NO;
        report.failureMessage = [NSString stringWithFormat:
            @"光影包 material 版本 %@，目标版本 v%llu；需要先转换（P0 暂未实现自动转换）",
            OPMaterialVersionList(report.materialVersions),
            (unsigned long long)targetMaterialVersion];
    } else if (encrypted > 0) {
        report.ok = NO;
        report.failureMessage = @"光影包包含加密 material，当前无法校验/转换";
    } else if (report.mixedMetal) {
        [warnings addObject:[NSString stringWithFormat:
            @"有 %lu/%lu 个 material 未包含 Metal，部分材质可能无法在 iOS 显示",
            (unsigned long)(materialCount - metal), (unsigned long)materialCount]];
        report.ok = YES;
    } else {
        report.ok = YES;
    }
    report.warnings = warnings;
    report.summary = [NSString stringWithFormat:
        @"material %lu 个 · Metal %lu 个 · Android-only %lu 个 · material 版本 %@",
        (unsigned long)materialCount, (unsigned long)metal,
        (unsigned long)androidOnly, OPMaterialVersionList(report.materialVersions)];
    return report;
}

+ (nullable NSString *)exportPack:(NSString *)packPath
                       toDirectory:(NSString *)directory
                     targetVersion:(NSString *)targetVersion
                             error:(NSString * _Nullable * _Nullable)errorOut
{
    NSFileManager *fm = [NSFileManager defaultManager];
    if (![fm fileExistsAtPath:packPath]) {
        OPSetError(errorOut, @"源光影包不存在");
        return nil;
    }
    if (directory.length == 0) {
        OPSetError(errorOut, @"输出目录无效");
        return nil;
    }
    NSString *stem = packPath.lastPathComponent.stringByDeletingPathExtension;
    NSString *version = targetVersion.length ? targetVersion : @"unknown";
    NSCharacterSet *bad = [NSCharacterSet characterSetWithCharactersInString:@"/\\:?%*|\"<>"];
    version = [[version componentsSeparatedByCharactersInSet:bad] componentsJoinedByString:@"_"];
    NSString *name = [NSString stringWithFormat:@"%@_ios_%@.mcpack", stem, version];
    NSString *dest = [directory stringByAppendingPathComponent:name];
    int n = 2;
    while ([fm fileExistsAtPath:dest]) {
        dest = [directory stringByAppendingPathComponent:
                [NSString stringWithFormat:@"%@_ios_%@_%d.mcpack", stem, version, n++]];
    }
    NSError *e = nil;
    NSString *partial = [dest stringByAppendingString:@".partial"];
    [fm removeItemAtPath:partial error:NULL];
    if (![fm copyItemAtPath:packPath toPath:partial error:&e]) {
        OPSetError(errorOut, [NSString stringWithFormat:@"复制光影包失败：%@",
                              e.localizedDescription ?: @"未知错误"]);
        return nil;
    }
    if (![fm moveItemAtPath:partial toPath:dest error:&e]) {
        [fm removeItemAtPath:partial error:NULL];
        OPSetError(errorOut, [NSString stringWithFormat:@"复制光影包失败：%@",
                              e.localizedDescription ?: @"未知错误"]);
        return nil;
    }
    return dest;
}

@end
