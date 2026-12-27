#import "GlassLocalization.h"
#import "DouyinCodec.h"
#import "Vendor/Zstd/zstd.h"
#import <dlfcn.h>

// 抖音 41.x 的液态玻璃 ABTest 开关名。LiqTab 在 AWEABTestManager.setAbTestData: 里
// 强制写入的就是这四个键（见 https://github.com/Yang-tfs/LiqTab 的 LTNativeGlassEnabler.m）。
static NSArray<NSString *> *DYKeys(void) {
    return @[@"aiDouyinEnableLiquidGlass",
             @"aiDouyinEnableFakeLiquidGlass",
             @"aiDouyinEnableLiquidGlassHighDynamic",
             @"aiDouyinEnableHighDynamicAnimationOnLiquidGlass"];
}

static id DYFail(NSError **error, NSString *message) {
    if (error) *error = [NSError errorWithDomain:@"DouyinCodec" code:1 userInfo:@{NSLocalizedDescriptionKey: message}];
    return nil;
}

static BOOL DYBool(id object) {
    return object && CFGetTypeID((__bridge CFTypeRef)object) == CFBooleanGetTypeID();
}

static CFTypeID (*DYUIDType)(void);
static uint32_t (*DYUIDValue)(CFTypeRef);
static CFTypeRef (*DYUIDCreate)(CFAllocatorRef, uint32_t);

static BOOL DYUIDReady(void) {
    static dispatch_once_t once;
    dispatch_once(&once, ^{
        DYUIDType = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDGetTypeID");
        DYUIDValue = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDGetValue");
        DYUIDCreate = dlsym(RTLD_DEFAULT, "_CFKeyedArchiverUIDCreate");
    });
    return DYUIDType && DYUIDValue && DYUIDCreate;
}

static id DYUID(NSUInteger value) {
    return CFBridgingRelease(DYUIDCreate(kCFAllocatorDefault, (uint32_t)value));
}

static id DYInputFail(NSError **error, NSInteger code, NSString *message, NSData *data) {
    // 只记录长度及八字节格式标记，不记录配置内容。
    NSMutableString *header = [NSMutableString string];
    const uint8_t *bytes = data.bytes;
    for (NSUInteger i = 0; i < MIN(data.length, 8); i++) [header appendFormat:@"%02x", bytes[i]];
    NSString *description = [NSString stringWithFormat:GLText(@"%@（%lu 字节，头部 %@）"), message,
                             (unsigned long)data.length, header.length ? header : GLText(@"空")];
    if (error) *error = [NSError errorWithDomain:@"DouyinCodec" code:code userInfo:@{
        NSLocalizedDescriptionKey: description,
        @"DouyinBlobLength": @(data.length),
        @"DouyinBlobHeader": header
    }];
    return nil;
}

@interface DouyinCodec (Private)
+ (BOOL)validateConfiguration:(NSDictionary *)dict error:(NSError **)error;
@end

@interface DYArchive : NSObject
@property NSMutableDictionary *plist;
@property NSMutableArray *objects;
@property NSMutableDictionary *root;
@property NSDictionary *rootRefs;
@property BOOL compressed;
- (instancetype)initWithData:(NSData *)data error:(NSError **)error;
- (id)resolve:(id)reference;
- (id)add:(id)object;
- (NSDictionary *)refs:(NSDictionary *)object error:(NSError **)error;
- (NSDictionary *)config:(NSError **)error;
- (NSData *)encode:(NSDictionary *)config error:(NSError **)error;
@end

@implementation DYArchive

- (id)resolve:(id)reference {
    if (!reference || CFGetTypeID((__bridge CFTypeRef)reference) != DYUIDType()) return nil;
    uint32_t index = DYUIDValue((__bridge CFTypeRef)reference);
    return index < self.objects.count ? self.objects[index] : nil;
}

- (id)add:(id)object {
    [self.objects addObject:object];
    return DYUID(self.objects.count - 1);
}

- (NSDictionary *)refs:(NSDictionary *)object error:(NSError **)error {
    if (![object isKindOfClass:NSDictionary.class]) return DYFail(error, GLText(@"抖音归档字典结构异常"));
    NSDictionary *type = [self resolve:object[@"$class"]];
    if (![type isKindOfClass:NSDictionary.class] ||
        ![@[@"NSDictionary", @"NSMutableDictionary"] containsObject:type[@"$classname"]]) {
        return DYFail(error, GLText(@"抖音归档字典类型不受支持"));
    }
    NSArray *keys = object[@"NS.keys"], *values = object[@"NS.objects"];
    if (![keys isKindOfClass:NSArray.class] || ![values isKindOfClass:NSArray.class] || keys.count != values.count) {
        return DYFail(error, GLText(@"抖音归档引用不完整"));
    }
    NSMutableDictionary *refs = [NSMutableDictionary dictionary];
    for (NSUInteger i = 0; i < keys.count; i++) {
        id key = [self resolve:keys[i]];
        if (![key isKindOfClass:NSString.class] || refs[key] || ![self resolve:values[i]]) {
            return DYFail(error, GLText(@"抖音归档存在重复键或无效引用"));
        }
        refs[key] = values[i];
    }
    return refs;
}

- (instancetype)initWithData:(NSData *)data error:(NSError **)error {
    if (!(self = [super init])) return nil;
    const uint8_t head[] = {0x74, 0x74, 0x7a, 0x69, 0x70, 1};
    if (data.length < 8 || data.length > 64 * 1024 * 1024) {
        return DYInputFail(error, 101, GLText(@"抖音主配置长度不受支持，未修改文件"), data);
    }
    BOOL binaryPlist = memcmp(data.bytes, "bplist00", 8) == 0;
    self.compressed = memcmp(data.bytes, head, 6) == 0;
    if (!binaryPlist && !self.compressed) {
        return DYInputFail(error, 102, GLText(@"抖音主配置头部不受支持（支持 bplist00 和 ttzip 01），未修改文件"), data);
    }
    if (!DYUIDReady()) {
        if (error) *error = [NSError errorWithDomain:@"DouyinCodec" code:100 userInfo:@{
            NSLocalizedDescriptionKey: GLText(@"抖音数据头部正确，但当前系统的归档 UID 接口不可用，未修改文件")
        }];
        return nil;
    }
    NSData *raw = data;
    if (self.compressed) {
        const void *bytes = (const uint8_t *)data.bytes + 6;
        size_t length = data.length - 6;
        unsigned long long size = ZSTD_getFrameContentSize(bytes, length);
        if (size == ZSTD_CONTENTSIZE_ERROR || (size != ZSTD_CONTENTSIZE_UNKNOWN && size > 128 * 1024 * 1024)) {
            return DYFail(error, GLText(@"抖音 Zstandard 数据无效或过大"));
        }
        if (size == ZSTD_CONTENTSIZE_UNKNOWN) {
            // 未记录解压尺寸的帧按流增长，避免在小内存设备上预分配 128 MB。
            ZSTD_DStream *stream = ZSTD_createDStream();
            if (!stream) return DYFail(error, GLText(@"无法创建抖音解压缓冲区"));
            size_t status = ZSTD_initDStream(stream);
            ZSTD_inBuffer input = {bytes, length, 0};
            NSMutableData *decoded = [NSMutableData data];
            uint8_t buffer[64 * 1024];
            BOOL valid = !ZSTD_isError(status);
            while (valid) {
                size_t before = input.pos;
                ZSTD_outBuffer output = {buffer, sizeof(buffer), 0};
                status = ZSTD_decompressStream(stream, &output, &input);
                if (ZSTD_isError(status) || decoded.length + output.pos > 128 * 1024 * 1024) { valid = NO; break; }
                [decoded appendBytes:buffer length:output.pos];
                if (status == 0 && input.pos == input.size) break;
                if ((input.pos == input.size && output.pos == 0) || (input.pos == before && output.pos == 0)) { valid = NO; break; }
            }
            ZSTD_freeDStream(stream);
            if (!valid) return DYFail(error, GLText(@"抖音 Zstandard 数据截断、损坏或过大"));
            raw = decoded;
        } else {
            NSMutableData *decoded = [NSMutableData dataWithLength:(NSUInteger)size];
            size_t count = ZSTD_decompress(decoded.mutableBytes, decoded.length, bytes, length);
            if (ZSTD_isError(count)) return DYFail(error, GLText(@"抖音 Zstandard 解压失败"));
            decoded.length = count;
            raw = decoded;
        }
    }
    id plist = [NSPropertyListSerialization propertyListWithData:raw options:NSPropertyListMutableContainersAndLeaves format:NULL error:error];
    if (![plist isKindOfClass:NSDictionary.class] || ![plist[@"$archiver"] isEqual:@"NSKeyedArchiver"] ||
        ![plist[@"$objects"] isKindOfClass:NSArray.class] || [plist[@"$objects"] count] > 2000000 ||
        ![plist[@"$top"] isKindOfClass:NSDictionary.class]) {
        return DYFail(error, GLText(@"抖音主配置归档结构不受支持"));
    }
    self.plist = plist;
    self.objects = plist[@"$objects"];
    self.root = [self resolve:plist[@"$top"][@"root"]];
    self.rootRefs = [self refs:self.root error:error];
    if (!self.rootRefs) return nil;
    return self;
}

- (NSDictionary *)config:(NSError **)error {
    NSMutableDictionary *result = [NSMutableDictionary dictionary];
    for (NSString *key in DYKeys()) {
        if (!self.rootRefs[key]) continue;
        id value = [self resolve:self.rootRefs[key]];
        if (!DYBool(value)) return DYFail(error, GLText(@"抖音玻璃实验不是布尔格式"));
        result[key] = value;
    }
    return result;
}

- (NSData *)encode:(NSDictionary *)config error:(NSError **)error {
    // 写入新布尔对象与新键值引用，不能更改被其他实验共享的旧对象。
    NSMutableArray *keys = [self.root[@"NS.keys"] mutableCopy];
    NSMutableArray *values = [self.root[@"NS.objects"] mutableCopy];
    if (!keys || !values || keys.count != values.count) return DYFail(error, GLText(@"抖音归档引用不完整"));
    for (NSString *name in DYKeys()) {
        NSUInteger index = NSNotFound;
        for (NSUInteger i = 0; i < keys.count; i++) if ([[self resolve:keys[i]] isEqual:name]) { index = i; break; }
        id value = config[name];
        if (value) {
            if (!DYBool(value)) return DYFail(error, GLText(@"抖音玻璃实验不是布尔格式"));
            id ref = [self add:value];
            if (index != NSNotFound) values[index] = ref;
            else { [keys addObject:[self add:name]]; [values addObject:ref]; }
        } else if (index != NSNotFound) {
            [keys removeObjectAtIndex:index];
            [values removeObjectAtIndex:index];
        }
    }
    NSMutableDictionary *root = [self.root mutableCopy];
    root[@"NS.keys"] = keys;
    root[@"NS.objects"] = values;
    NSMutableDictionary *top = [self.plist[@"$top"] mutableCopy];
    top[@"root"] = [self add:root];
    self.plist[@"$top"] = top;
    NSData *raw = [NSPropertyListSerialization dataWithPropertyList:self.plist format:NSPropertyListBinaryFormat_v1_0 options:0 error:error];
    if (!raw) return nil;
    // 格式由当前数据决定，不按机型或版本分支，也不拿备份的封装覆盖当前封装。
    if (!self.compressed) return raw;
    NSMutableData *compressed = [NSMutableData dataWithLength:ZSTD_compressBound(raw.length)];
    size_t n = ZSTD_compress(compressed.mutableBytes, compressed.length, raw.bytes, raw.length, 3);
    if (ZSTD_isError(n)) return DYFail(error, GLText(@"抖音 Zstandard 压缩失败"));
    compressed.length = n;
    const uint8_t head[] = {0x74, 0x74, 0x7a, 0x69, 0x70, 1};
    NSMutableData *out = [NSMutableData dataWithBytes:head length:6];
    [out appendData:compressed];
    return out;
}

@end

@implementation DouyinCodec

+ (nullable NSString *)keysContaining:(NSData *)data substrings:(NSArray<NSString *> *)parts limit:(NSUInteger)limit {
    NSError *error = nil;
    DYArchive *archive = [[DYArchive alloc] initWithData:data error:&error];
    if (!archive) return [NSString stringWithFormat:@"解析失败：%@", error.localizedDescription ?: @""];
    NSMutableArray<NSString *> *hits = [NSMutableArray array];
    NSArray<NSString *> *keys = [archive.rootRefs.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [(NSString *)a compare:(NSString *)b options:NSCaseInsensitiveSearch];
    }];
    for (NSString *key in keys) {
        NSString *lower = [key lowercaseString];
        for (NSString *part in parts) {
            if ([lower containsString:[part lowercaseString]]) {
                [hits addObject:key.length > 120 ? [key substringToIndex:120] : key];
                break;
            }
        }
        if (hits.count >= limit) break;
    }
    return hits.count ? [hits componentsJoinedByString:@" | "] : @"无";
}

+ (nullable NSString *)blobInfo:(NSData *)data {
    NSError *error = nil;
    DYArchive *archive = [[DYArchive alloc] initWithData:data error:&error];
    if (!archive) return [NSString stringWithFormat:@"归档解析失败：%@", error.localizedDescription ?: @""];
    NSDictionary *refs = archive.rootRefs;
    NSArray *keys = [refs.allKeys sortedArrayUsingComparator:^NSComparisonResult(id a, id b) {
        return [(NSString *)a compare:(NSString *)b];
    }];
    NSMutableString *sample = [NSMutableString string];
    NSUInteger limit = MIN(keys.count, 12);
    for (NSUInteger i = 0; i < limit; i++) {
        NSString *key = keys[i];
        NSString *shortKey = key.length > 48 ? [[key substringToIndex:48] stringByAppendingString:@"…"] : key;
        [sample appendFormat:@"%@; ", shortKey];
    }
    NSMutableString *sampleClasses = [NSMutableString string];
    NSUInteger shown = 0;
    for (NSString *key in keys) {
        if (shown >= 6) break;
        id value = [archive resolve:refs[key]];
        NSString *shortKey = key.length > 28 ? [[key substringToIndex:28] stringByAppendingString:@"…"] : key;
        [sampleClasses appendFormat:@"%@:%@; ", shortKey, value ? NSStringFromClass([value class]) : @"空"];
        shown++;
    }
    NSMutableString *present = [NSMutableString string];
    for (NSString *name in DYKeys()) {
        if (refs[name] == nil) { [present appendFormat:@"%@:无 ", name]; continue; }
        id value = [archive resolve:refs[name]];
        [present appendFormat:@"%@:%@ ", name, [value class] ? NSStringFromClass([value class]) : @"空"];
    }
    return [NSString stringWithFormat:@"归档顶层键=0x%lx 样例=[%@] 值类型=[%@] 目标键=[%@]",
            (unsigned long)keys.count, sample, sampleClasses, present];
}

+ (NSArray<NSString *> *)glassKeys {
    return DYKeys();
}

+ (BOOL)validateConfiguration:(NSDictionary *)dict error:(NSError **)error {
    if (dict && ![dict isKindOfClass:NSDictionary.class]) {
        DYFail(error, GLText(@"抖音玻璃实验不是字典格式"));
        return NO;
    }
    for (NSString *key in DYKeys()) {
        if (dict[key] && !DYBool(dict[key])) {
            DYFail(error, GLText(@"抖音玻璃实验不是布尔格式"));
            return NO;
        }
    }
    return YES;
}

+ (NSDictionary *)configurationState:(NSDictionary *)root error:(NSError **)error {
    if (![self validateConfiguration:root error:error]) return nil;
    NSMutableDictionary *state = [NSMutableDictionary dictionary];
    for (NSString *key in DYKeys()) state[key] = root[key] ?: @NO;
    return state;
}

+ (NSDictionary *)patchConfiguration:(NSDictionary *)root enabled:(BOOL)enabled original:(NSDictionary *)original error:(NSError **)error {
    if (![self validateConfiguration:root error:error]) return nil;
    if (original && ![self validateConfiguration:original error:error]) return nil;
    NSMutableDictionary *out = [root mutableCopy];
    for (NSString *key in DYKeys()) {
        if (original) {
            if (original[key]) out[key] = original[key];
            else [out removeObjectForKey:key];
        } else {
            out[key] = @(enabled);
        }
    }
    return out;
}

+ (NSDictionary *)blobState:(NSData *)data error:(NSError **)error {
    DYArchive *archive = [[DYArchive alloc] initWithData:data error:error];
    if (!archive) return nil;
    NSDictionary *config = [archive config:error];
    if (!config) return nil;
    NSDictionary *state = [self configurationState:config error:error];
    if (!state) return nil;
    NSMutableDictionary *result = [state mutableCopy];
    result[@"encoding"] = archive.compressed ? @"ttzip-zstd" : @"bplist";
    return result;
}

+ (NSData *)patchBlob:(NSData *)data enabled:(BOOL)enabled original:(NSData *)original error:(NSError **)error {
    DYArchive *archive = [[DYArchive alloc] initWithData:data error:error];
    if (!archive) return nil;
    NSDictionary *config = [archive config:error], *baseline = nil;
    if (!config) return nil;
    if (original) {
        DYArchive *saved = [[DYArchive alloc] initWithData:original error:error];
        if (!saved) return nil;
        baseline = [saved config:error];
        if (!baseline) return nil;
    }
    NSDictionary *patched = [self patchConfiguration:config enabled:enabled original:baseline error:error];
    if (!patched) return nil;
    if ([patched isEqual:config]) return data;
    NSData *out = [archive encode:patched error:error];
    if (!out || ![self blobState:out error:error]) return nil;
    return out;
}

+ (NSDictionary *)chunkObject:(NSData *)data error:(NSError **)error {
    const uint8_t head[] = {0x46, 0x76, 0x53, 0x31, 1, 0, 0, 0};
    uint32_t size = 0;
    if (data.length < 12 || data.length > 64 * 1024 * 1024 || memcmp(data.bytes, head, 8)) {
        return DYFail(error, GLText(@"抖音辅助缓存头部不受支持"));
    }
    memcpy(&size, (const uint8_t *)data.bytes + 8, 4);
    if (CFSwapInt32LittleToHost(size) != data.length - 12) {
        return DYFail(error, GLText(@"抖音辅助缓存长度不一致"));
    }
    id object = [NSJSONSerialization JSONObjectWithData:[data subdataWithRange:NSMakeRange(12, data.length - 12)]
                                                options:NSJSONReadingMutableContainers error:error];
    return [object isKindOfClass:NSDictionary.class] ? object : DYFail(error, GLText(@"抖音辅助缓存不是 JSON 字典"));
}

+ (NSData *)encodeChunk:(NSDictionary *)object error:(NSError **)error {
    NSData *raw = [NSJSONSerialization dataWithJSONObject:object
                                                  options:NSJSONWritingSortedKeys | NSJSONWritingWithoutEscapingSlashes
                                                    error:error];
    if (!raw || raw.length > 64 * 1024 * 1024) return DYFail(error, GLText(@"抖音辅助缓存无法编码或过大"));
    const uint8_t head[] = {0x46, 0x76, 0x53, 0x31, 1, 0, 0, 0};
    uint32_t size = CFSwapInt32HostToLittle((uint32_t)raw.length);
    NSMutableData *out = [NSMutableData dataWithBytes:head length:8];
    [out appendBytes:&size length:4];
    [out appendData:raw];
    return out;
}

@end
