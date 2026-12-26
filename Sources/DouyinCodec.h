#import <Foundation/Foundation.h>
NS_ASSUME_NONNULL_BEGIN

/// 抖音 AWEStorage 归档里四个液态玻璃 ABTest 开关的编解码。
/// 归档可能是二进制 plist，也可能是 `ttzip` 头 + Zstandard 压缩的二进制 plist。
@interface DouyinCodec : NSObject
+ (NSArray<NSString *> *)glassKeys;
+ (nullable NSDictionary *)blobState:(NSData *)data error:(NSError **)error;
+ (nullable NSData *)patchBlob:(NSData *)data enabled:(BOOL)enabled original:(nullable NSData *)original error:(NSError **)error;
+ (nullable NSDictionary *)chunkObject:(NSData *)data error:(NSError **)error;
+ (nullable NSData *)encodeChunk:(NSDictionary *)object error:(NSError **)error;
+ (nullable NSDictionary *)configurationState:(NSDictionary *)root error:(NSError **)error;
+ (nullable NSDictionary *)patchConfiguration:(NSDictionary *)root enabled:(BOOL)enabled original:(nullable NSDictionary *)original error:(NSError **)error;
@end

NS_ASSUME_NONNULL_END
