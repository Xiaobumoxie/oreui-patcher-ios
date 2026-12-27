#import <Foundation/Foundation.h>
#import <stdint.h>

NS_ASSUME_NONNULL_BEGIN

@interface OPShaderTarget : NSObject
@property (nonatomic, copy) NSString *bundleID;
@property (nonatomic, copy) NSString *shortVersion;
@property (nonatomic, copy) NSString *buildVersion;
@property (nonatomic, assign) uint64_t materialVersion;
@property (nonatomic, assign) NSUInteger materialCount;
@property (nonatomic, assign) BOOL renderDragon;
@end

@interface OPVersionResolver : NSObject
+ (nullable OPShaderTarget *)resolveIPA:(NSString *)ipaPath
                                  error:(NSString * _Nullable * _Nullable)errorOut;
@end

@interface OPShaderPackReport : NSObject
@property (nonatomic, assign) BOOL ok;
@property (nonatomic, assign) BOOL manifestOK;
@property (nonatomic, assign) BOOL rendererOK;
@property (nonatomic, assign) NSUInteger materialCount;
@property (nonatomic, assign) NSUInteger metalMaterialCount;
@property (nonatomic, assign) NSUInteger androidOnlyMaterialCount;
@property (nonatomic, assign) NSUInteger versionMismatchCount;
@property (nonatomic, assign) NSUInteger encryptedMaterialCount;
@property (nonatomic, assign) uint64_t targetMaterialVersion;
@property (nonatomic, copy) NSArray<NSNumber *> *materialVersions;
@property (nonatomic, copy) NSArray<NSString *> *warnings;
@property (nonatomic, assign) BOOL mixedMetal;
@property (nonatomic, copy) NSString *failureMessage;
@property (nonatomic, copy) NSString *summary;
@end

@interface OPShaderPackageValidator : NSObject
+ (nullable OPShaderPackReport *)validatePack:(NSString *)packPath
                         targetMaterialVersion:(uint64_t)targetMaterialVersion
                                         error:(NSString * _Nullable * _Nullable)errorOut;
+ (nullable NSString *)exportPack:(NSString *)packPath
                       toDirectory:(NSString *)directory
                     targetVersion:(NSString *)targetVersion
                             error:(NSString * _Nullable * _Nullable)errorOut;
@end

NS_ASSUME_NONNULL_END
