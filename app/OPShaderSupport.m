#import "OPShaderSupport.h"

#include "material_convert.h"
#include "material_probe.h"
#include "zipipa.h"

#include <limits.h>
#include <stdio.h>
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
    target.materialFormatIteration = -1;

    if (materialCount > 0) {
        NSData *sample = OPReadZipEntry(&zr, sampleIdx, OPMaterialMaxBytes, errorOut);
        if (!sample) {
            zip_close(&zr);
            return nil;
        }
        OPMaterialFormatInfo format;
        char ferr[256] = {0};
        OPMaterialProbeResult probe;
        char perr[256] = {0};
        if (op_material_detect_format(sample.bytes, sample.length, &format,
                                      ferr, sizeof(ferr)) == 0) {
            target.materialVersion = format.version;
            target.materialFormatIteration = format.iteration;
        } else if (op_material_probe(sample.bytes, sample.length,
                                     &probe, perr, sizeof(perr)) == 0) {
            target.materialVersion = probe.version;
        } else {
            zip_close(&zr);
            OPSetError(errorOut, [NSString stringWithFormat:@"目标 material 样例（%@）解析失败：%s",
                                  sampleName ?: @"?", ferr[0] ? ferr : perr]);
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

@implementation OPShaderExportResult
@end

/* Decide whether one material entry must be converted for export.
   Returns 0 on success; sets *needsConversion and, on failure, *why. */
static int OPMaterialExportDecision(NSData *data, uint64_t targetVersion,
                                    int targetIteration, BOOL *needsConversion,
                                    NSString * _Nullable * _Nullable why)
{
    OPMaterialFormatInfo format;
    char ferr[256] = {0};
    if (op_material_detect_format(data.bytes, data.length, &format,
                                  ferr, sizeof(ferr)) == 0) {
        BOOL needs = (format.version != targetVersion);
        if (!needs && (targetVersion == 26 || targetVersion == 28) && targetIteration >= 0) {
            needs = (format.iteration != targetIteration);
        }
        BOOL canConvert = (targetVersion == 26 || targetVersion == 28) &&
            targetIteration >= 0 && format.version <= 26;
        if (needs && !canConvert) {
            if (why) *why = [NSString stringWithFormat:
                @"material v%u.%d 无法自动转换到目标 v%llu",
                format.version, format.iteration, (unsigned long long)targetVersion];
            return -1;
        }
        if (needsConversion) *needsConversion = needs;
        return 0;
    }

    OPMaterialProbeResult probe;
    char perr[256] = {0};
    if (op_material_probe(data.bytes, data.length, &probe,
                          perr, sizeof(perr)) != 0) {
        if (why) *why = [NSString stringWithFormat:@"material 解析失败：%s", ferr];
        return -1;
    }
    if (probe.encrypted) {
        if (why) *why = @"包含加密 material，当前无法转换";
        return -1;
    }
    if (probe.version != targetVersion) {
        if (why) *why = [NSString stringWithFormat:
            @"material v%llu 无法解析/转换到目标 v%llu",
            (unsigned long long)probe.version,
            (unsigned long long)targetVersion];
        return -1;
    }
    if (needsConversion) *needsConversion = NO;
    return 0;
}

/* Minecraft's resource-pack JSON parser accepts comments, while
   NSJSONSerialization does not.  Strip line and block comments outside
   strings, plus a leading UTF-8 BOM, before parsing manifests. */
static NSString * _Nullable OPStripJSONComments(NSString *text)
{
    if (text.length == 0) return text;
    NSUInteger len = text.length;
    unichar *chars = (unichar *)malloc(len * sizeof(unichar));
    if (!chars) return nil;
    [text getCharacters:chars range:NSMakeRange(0, len)];
    NSUInteger out = 0;
    BOOL inString = NO, escaped = NO, lineComment = NO, blockComment = NO;
    for (NSUInteger i = 0; i < len; i++) {
        unichar c = chars[i];
        unichar next = (i + 1 < len) ? chars[i + 1] : 0;
        if (lineComment) {
            if (c == '\n' || c == '\r') { lineComment = NO; chars[out++] = c; }
            continue;
        }
        if (blockComment) {
            if (c == '*' && next == '/') { blockComment = NO; i++; }
            continue;
        }
        if (inString) {
            chars[out++] = c;
            if (escaped) escaped = NO;
            else if (c == '\\') escaped = YES;
            else if (c == '"') inString = NO;
            continue;
        }
        if (c == '"') { inString = YES; chars[out++] = c; continue; }
        if (c == '/' && next == '/') { lineComment = YES; i++; continue; }
        if (c == '/' && next == '*') { blockComment = YES; i++; continue; }
        if (c == 0xFEFF && out == 0) continue;
        chars[out++] = c;
    }
    NSString *result = [NSString stringWithCharacters:chars length:out];
    free(chars);
    return result;
}

@implementation OPShaderPackageValidator

+ (nullable OPShaderPackReport *)validatePack:(NSString *)packPath
                         targetMaterialVersion:(uint64_t)targetMaterialVersion
                        targetFormatIteration:(int)targetFormatIteration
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

    BOOL nonUTF8Manifest = NO;
    NSString *manifestText = [[NSString alloc] initWithData:manifestData
                                                   encoding:NSUTF8StringEncoding];
    if (!manifestText) {
        manifestText = [[NSString alloc] initWithData:manifestData
                                             encoding:NSWindowsCP1252StringEncoding];
        nonUTF8Manifest = (manifestText != nil);
    }
    id manifest = nil;
    if (manifestText) {
        NSString *stripped = OPStripJSONComments(manifestText);
        NSData *converted = [stripped dataUsingEncoding:NSUTF8StringEncoding];
        if (converted) {
            manifest = [NSJSONSerialization JSONObjectWithData:converted options:0 error:NULL];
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
    report.targetFormatIteration = targetFormatIteration;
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
    NSUInteger convertible = 0;
    BOOL needsConversion = NO;
    NSString *conversionError = nil;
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
        unsigned metalCount = probe.metal_count;
        unsigned androidCount = probe.android_count;
        if (probe.version >= 28 && !probe.encrypted) {
            OPMaterialPlatformCounts counts;
            char cerr[256] = {0};
            if (op_material_platform_counts(data.bytes, data.length,
                                            &counts, cerr, sizeof(cerr)) == 0) {
                metalCount = counts.metal;
                androidCount = counts.android;
            } else {
                firstReadError = [NSString stringWithFormat:@"%@ 解析失败：%s",
                                  entryName, cerr[0] ? cerr : "未知错误"];
                break;
            }
        }
        [versionSet addObject:@(probe.version)];
        if (metalCount > 0) metal++;
        if (metalCount == 0 && androidCount > 0) androidOnly++;
        if (probe.encrypted) encrypted++;
        if (targetMaterialVersion != 0 && probe.version != targetMaterialVersion) mismatch++;

        /* For v26/v28 targets, also compare the format iteration so older
           packs can be rewritten to the exact format shipped by the game. */
        BOOL wantDetect = (targetMaterialVersion == 26 || targetMaterialVersion == 28) ||
                          (probe.version != targetMaterialVersion);
        if (!probe.encrypted && wantDetect && !conversionError) {
            OPMaterialFormatInfo format;
            char ferr[256] = {0};
            if (op_material_detect_format(data.bytes, data.length,
                                          &format, ferr, sizeof(ferr)) == 0) {
                BOOL needs = (format.version != targetMaterialVersion);
                if (!needs && (targetMaterialVersion == 26 || targetMaterialVersion == 28) &&
                    targetFormatIteration >= 0) {
                    needs = (format.iteration != targetFormatIteration);
                }
                if (needs) {
                    BOOL canConvert = (targetMaterialVersion == 26 ||
                                       targetMaterialVersion == 28) &&
                        targetFormatIteration >= 0 && format.version <= 26;
                    if (canConvert) {
                        needsConversion = YES;
                        convertible++;
                    } else if (format.version != targetMaterialVersion) {
                        conversionError = [NSString stringWithFormat:
                            @"%@ 是 material v%u.%d，目标 v%llu；当前无法自动转换",
                            entryName, format.version, format.iteration,
                            (unsigned long long)targetMaterialVersion];
                    }
                }
            } else if (probe.version != targetMaterialVersion) {
                conversionError = [NSString stringWithFormat:
                    @"%@ 无法解析/转换：%s", entryName, ferr];
            }
        }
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
    report.convertibleMaterialCount = convertible;
    report.requiresConversion = needsConversion;
    report.materialVersions = [[versionSet allObjects]
        sortedArrayUsingComparator:^NSComparisonResult(NSNumber *a, NSNumber *b) {
            return [a compare:b];
        }];
    report.mixedMetal = (metal > 0 && metal < materialCount);

    if (metal == 0) {
        report.ok = NO;
        report.failureMessage = @"未检测到 iOS Metal 着色器，疑似 Android GLSL/ESSL 专用光影包";
    } else if (encrypted > 0) {
        report.ok = NO;
        report.failureMessage = @"光影包包含加密 material，当前无法校验/转换";
    } else if (conversionError) {
        report.ok = NO;
        report.failureMessage = conversionError;
    } else if (mismatch > 0 && !needsConversion) {
        report.ok = NO;
        report.failureMessage = [NSString stringWithFormat:
            @"光影包 material 版本 %@，目标版本 v%llu；无法自动转换",
            OPMaterialVersionList(report.materialVersions),
            (unsigned long long)targetMaterialVersion];
    } else if (report.mixedMetal) {
        [warnings addObject:[NSString stringWithFormat:
            @"有 %lu/%lu 个 material 未包含 Metal，部分材质可能无法在 iOS 显示",
            (unsigned long)(materialCount - metal), (unsigned long)materialCount]];
        report.ok = YES;
    } else {
        report.ok = YES;
    }
    report.warnings = warnings;
    NSString *summary = [NSString stringWithFormat:
        @"material %lu 个 · Metal %lu 个 · Android-only %lu 个 · material 版本 %@",
        (unsigned long)materialCount, (unsigned long)metal,
        (unsigned long)androidOnly, OPMaterialVersionList(report.materialVersions)];
    if (needsConversion) {
        summary = [summary stringByAppendingFormat:
            @" · 将转换 %lu 个到 v%llu.%d",
            (unsigned long)convertible, (unsigned long long)targetMaterialVersion,
            targetFormatIteration];
    }
    report.summary = summary;
    return report;
}

static int OPExportCancelled(void *context, uint64_t done, uint64_t total)
{
    BOOL (*check)(void) = *(BOOL (**)(void))context;
    return check();
}

static BOOL OPCopyShader(NSString *source, NSString *partial, BOOL (*cancelled)(void), BOOL *wasCancelled)
{
    FILE *in = fopen(source.fileSystemRepresentation, "rb");
    if (!in) return NO;
    FILE *out = fopen(partial.fileSystemRepresentation, "wbx");
    BOOL ok = out != NULL;
    unsigned char buf[65536];
    while (ok) {
        if (cancelled()) { *wasCancelled = YES; break; }
        size_t n = fread(buf, 1, sizeof(buf), in);
        if (n && fwrite(buf, 1, n, out) != n) ok = NO;
        if (n < sizeof(buf)) {
            if (ferror(in)) ok = NO;
            break;
        }
    }
    if (fclose(in) != 0) ok = NO;
    if (out && fclose(out) != 0) ok = NO;
    return ok && !*wasCancelled;
}

// 最后一次检查是取消截止点。开始正式保存后不撤销已发布的文件。
static BOOL OPPublishShader(NSString *partial, NSString *dest, BOOL (*cancelled)(void),
                            BOOL *wasCancelled, NSString **errorOut)
{
    NSFileManager *fm = NSFileManager.defaultManager;
    NSError *error = nil;
    BOOL stopped = cancelled();
    *wasCancelled = stopped;
    if (!stopped && [fm moveItemAtPath:partial toPath:dest error:&error]) return YES;
    [fm removeItemAtPath:partial error:NULL];
    OPSetError(errorOut, stopped ? @"已取消" : error.localizedDescription);
    return NO;
}

+ (nullable OPShaderExportResult *)exportPack:(NSString *)packPath
                                  toDirectory:(NSString *)directory
                                targetVersion:(NSString *)targetVersion
                        targetMaterialVersion:(uint64_t)targetMaterialVersion
                      targetFormatIteration:(int)targetFormatIteration
                                  cancelled:(BOOL (*)(void))cancelled
                               wasCancelled:(BOOL *)wasCancelled
                                        error:(NSString * _Nullable * _Nullable)errorOut
{
    *wasCancelled = NO;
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
    NSString *partial = [directory stringByAppendingPathComponent:
                         [NSUUID.UUID.UUIDString stringByAppendingString:@".partial"]];

    zip_reader scan;
    memset(&scan, 0, sizeof(scan));
    char zerr[512] = {0};
    if (zip_open(&scan, packPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 mcpack/zip：%s", zerr]);
        return nil;
    }
    BOOL needsConversion = NO;
    NSString *decisionError = nil;
    for (size_t i = 0; i < scan.n && !decisionError; i++) {
        if (cancelled()) { *wasCancelled = YES; decisionError = @"已取消"; break; }
        const char *entryName = scan.ents[i].name;
        if (!OPIsRendererPath(entryName)) continue;
        size_t l = strlen(entryName);
        if (l <= 13 || strcmp(entryName + l - 13, ".material.bin") != 0) continue;
        NSData *data = OPReadZipEntry(&scan, i, OPMaterialMaxBytes, NULL);
        if (!data) {
            decisionError = [NSString stringWithFormat:@"无法读取 %s", entryName];
            break;
        }
        BOOL needs = NO;
        NSString *why = nil;
        if (OPMaterialExportDecision(data, targetMaterialVersion,
                                     targetFormatIteration, &needs, &why) != 0) {
            decisionError = [NSString stringWithFormat:@"%@：%@",
                             [NSString stringWithUTF8String:entryName],
                             why ?: @"material 无法转换"];
            break;
        }
        if (needs) needsConversion = YES;
    }
    zip_close(&scan);
    if (decisionError) {
        OPSetError(errorOut, decisionError);
        return nil;
    }

    OPShaderExportResult *result = [[OPShaderExportResult alloc] init];
    result.path = dest;
    result.convertedMaterialCount = 0;

    if (!needsConversion) {
        if (!OPCopyShader(packPath, partial, cancelled, wasCancelled)) {
            [fm removeItemAtPath:partial error:NULL];
            OPSetError(errorOut, *wasCancelled ? @"已取消" : @"复制光影包失败");
            return nil;
        }
        if (!OPPublishShader(partial, dest, cancelled, wasCancelled, errorOut)) return nil;
        return result;
    }

    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    if (zip_open(&zr, packPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 mcpack/zip：%s", zerr]);
        return nil;
    }
    zip_writer zw;
    memset(&zw, 0, sizeof(zw));
    char werr[512] = {0};
    if (zw_open(&zw, partial.fileSystemRepresentation, werr, sizeof(werr)) != 0) {
        zip_close(&zr);
        [fm removeItemAtPath:partial error:NULL];
        OPSetError(errorOut, [NSString stringWithFormat:@"无法创建光影包：%s", werr]);
        return nil;
    }
    zw_set_compression(&zw, 6);
    zw_set_progress(&zw, OPExportCancelled, &cancelled);
    zw_set_copy_progress(&zw, OPExportCancelled, &cancelled, 0, UINT64_MAX);

    NSUInteger converted = 0;
    NSString *tmpPath = [NSTemporaryDirectory() stringByAppendingPathComponent:
        [NSString stringWithFormat:@"opmat-%@.material.bin", NSUUID.UUID.UUIDString]];
    char rerr[512] = {0};
    int rc = 0;
    for (size_t i = 0; i < zr.n && rc == 0; i++) {
        if (cancelled()) { rc = -1; break; }
        const char *entryName = zr.ents[i].name;
        BOOL isMaterial = OPIsRendererPath(entryName);
        if (isMaterial) {
            size_t l = strlen(entryName);
            isMaterial = l > 13 &&
                strcmp(entryName + l - 13, ".material.bin") == 0;
        }
        if (!isMaterial) {
            rc = zw_copy_entry(&zw, &zr, i, rerr, sizeof(rerr));
            continue;
        }
        NSData *data = OPReadZipEntry(&zr, i, OPMaterialMaxBytes, NULL);
        if (!data) {
            OPSetError(errorOut, [NSString stringWithFormat:@"无法读取 %s", entryName]);
            rc = -1;
            break;
        }
        BOOL needs = NO;
        NSString *why = nil;
        if (OPMaterialExportDecision(data, targetMaterialVersion,
                                     targetFormatIteration, &needs, &why) != 0) {
            OPSetError(errorOut, [NSString stringWithFormat:@"%s：%@",
                                  entryName, why ?: @"material 无法转换"]);
            rc = -1;
            break;
        }
        if (!needs) {
            rc = zw_copy_entry(&zw, &zr, i, rerr, sizeof(rerr));
            continue;
        }
        uint8_t *convertedData = NULL;
        size_t convertedLen = 0;
        char cerr[512] = {0};
        if (op_material_convert_to(data.bytes, data.length,
                                   (uint32_t)targetMaterialVersion,
                                   targetFormatIteration,
                                   &convertedData, &convertedLen,
                                   cerr, sizeof(cerr)) != 0) {
            OPSetError(errorOut, [NSString stringWithFormat:@"%s 转换失败：%s",
                                  entryName, cerr]);
            rc = -1;
            break;
        }
        if (cancelled()) { free(convertedData); rc = -1; break; }
        NSData *outData = [NSData dataWithBytesNoCopy:convertedData
                                               length:convertedLen
                                         freeWhenDone:YES];
        NSError *writeErr = nil;
        if (![outData writeToFile:tmpPath options:NSDataWritingAtomic error:&writeErr]) {
            OPSetError(errorOut, [NSString stringWithFormat:@"写入临时 material 失败：%@",
                                  writeErr.localizedDescription ?: @"未知错误"]);
            rc = -1;
            break;
        }
        rc = zw_replace_entry(&zw, &zr, i, tmpPath.fileSystemRepresentation,
                              rerr, sizeof(rerr));
        [fm removeItemAtPath:tmpPath error:NULL];
        if (rc == 0) converted++;
    }
    zip_close(&zr);
    [fm removeItemAtPath:tmpPath error:NULL];

    if (cancelled()) {
        *wasCancelled = YES;
        OPSetError(errorOut, @"已取消");
        rc = -1;
    }
    if (rc == 0) {
        if (zw_finish(&zw, werr, sizeof(werr)) != 0) rc = -1;
    }
    if (rc != 0) {
        zw_abort(&zw);
        [fm removeItemAtPath:partial error:NULL];
        if (!errorOut || !*errorOut) {
            OPSetError(errorOut, [NSString stringWithFormat:@"重写光影包失败：%s",
                                  rerr[0] ? rerr : werr]);
        }
        return nil;
    }
    int closeResult = fclose(zw.f);
    zw.f = NULL;
    zw_abort(&zw);
    if (closeResult != 0) {
        [fm removeItemAtPath:partial error:NULL];
        OPSetError(errorOut, @"关闭光影包失败");
        return nil;
    }
    if (!OPPublishShader(partial, dest, cancelled, wasCancelled, errorOut)) return nil;
    result.convertedMaterialCount = converted;
    return result;
}

+ (NSArray<NSDictionary<NSString *, id> *> *)nestedPacksInWrapper:(NSString *)packPath
                                                              error:(NSString * _Nullable * _Nullable)errorOut
{
    NSMutableArray<NSDictionary<NSString *, id> *> *candidates = [NSMutableArray array];
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    char zerr[512] = {0};
    if (zip_open(&zr, packPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 mcpack/zip：%s", zerr]);
        return candidates;
    }
    if (zip_find(&zr, "manifest.json") >= 0) {
        zip_close(&zr);
        return candidates;   /* 已经是单包，不需要内层选择 */
    }
    for (size_t i = 0; i < zr.n; i++) {
        if (zr.ents[i].usize == 0) continue;
        NSString *name = [NSString stringWithUTF8String:zr.ents[i].name];
        if (!name || [name containsString:@"__MACOSX/"]) continue;
        if (![name.lowercaseString hasSuffix:@".mcpack"]) continue;
        [candidates addObject:@{@"name": name, @"size": @(zr.ents[i].usize)}];
    }
    zip_close(&zr);
    [candidates sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        NSString *an = a[@"name"], *bn = b[@"name"];
        BOOL ai = [an rangeOfString:@"ios" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [an rangeOfString:@"hynis" options:NSCaseInsensitiveSearch].location != NSNotFound;
        BOOL bi = [bn rangeOfString:@"ios" options:NSCaseInsensitiveSearch].location != NSNotFound ||
                  [bn rangeOfString:@"hynis" options:NSCaseInsensitiveSearch].location != NSNotFound;
        if (ai != bi) return ai ? NSOrderedAscending : NSOrderedDescending;
        return [an localizedStandardCompare:bn];
    }];
    return candidates;
}

+ (nullable NSString *)extractNestedPack:(NSString *)packPath
                                  entry:(NSString *)entryName
                                 toPath:(NSString *)destinationPath
                                  error:(NSString * _Nullable * _Nullable)errorOut
{
    zip_reader zr;
    memset(&zr, 0, sizeof(zr));
    char zerr[512] = {0};
    if (zip_open(&zr, packPath.fileSystemRepresentation, zerr, sizeof(zerr)) != 0) {
        OPSetError(errorOut, [NSString stringWithFormat:@"不是有效的 mcpack/zip：%s", zerr]);
        return nil;
    }
    long idx = zip_find(&zr, entryName.UTF8String);
    if (idx < 0) {
        zip_close(&zr);
        OPSetError(errorOut, @"合集包里找不到选中的内层光影包");
        return nil;
    }
    NSString *partial = [destinationPath stringByAppendingString:@".partial"];
    NSFileManager *fm = [NSFileManager defaultManager];
    [fm createDirectoryAtPath:destinationPath.stringByDeletingLastPathComponent
  withIntermediateDirectories:YES attributes:nil error:NULL];
    [fm removeItemAtPath:partial error:NULL];
    if (zip_extract(&zr, (size_t)idx, partial.fileSystemRepresentation,
                    zerr, sizeof(zerr)) != 0) {
        zip_close(&zr);
        [fm removeItemAtPath:partial error:NULL];
        OPSetError(errorOut, [NSString stringWithFormat:@"解出内层光影包失败：%s", zerr]);
        return nil;
    }
    zip_close(&zr);
    [fm removeItemAtPath:destinationPath error:NULL];
    NSError *moveError = nil;
    if (![fm moveItemAtPath:partial toPath:destinationPath error:&moveError]) {
        [fm removeItemAtPath:partial error:NULL];
        OPSetError(errorOut, [NSString stringWithFormat:@"保存内层光影包失败：%@",
                              moveError.localizedDescription ?: @"未知错误"]);
        return nil;
    }
    return destinationPath;
}

@end
