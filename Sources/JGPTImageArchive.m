#import "JGPTImageArchive.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"
#import "JGPTWeChat.h"
#import <UIKit/UIKit.h>

static NSString * const kDescFile = @"image_desc.json";
static NSString * const kImagesDir = @"images";

@interface JGPTImageArchive ()
@property (nonatomic, strong) NSMutableDictionary<NSString*,NSString*> *descs;
@property (nonatomic, strong) NSRecursiveLock *lock;
@end

@implementation JGPTImageArchive

+ (instancetype)shared {
    static JGPTImageArchive *s = nil;
    static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[JGPTImageArchive alloc] init]; });
    return s;
}

- (instancetype)init {
    if (self = [super init]) {
        _descs = [NSMutableDictionary dictionary];
        _lock = [[NSRecursiveLock alloc] init];
        [self loadDescs];
    }
    return self;
}

- (void)loadDescs {
    NSString *p = [self descPath];
    NSData *d = [NSData dataWithContentsOfFile:p];
    if (!d) return;
    NSDictionary *j = [NSJSONSerialization JSONObjectWithData:d options:0 error:nil];
    if ([j isKindOfClass:[NSDictionary class]]) self.descs = [j mutableCopy];
}

- (NSString *)descPath {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
    return [base stringByAppendingPathComponent:kDescFile];
}

- (NSString *)imagesDir {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    NSString *dir = [base stringByAppendingPathComponent:kImagesDir];
    [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
    return dir;
}

#pragma mark - 存档

- (NSString *)archiveImageFrom:(id)msgWrap messageKey:(NSString *)messageKey {
    if (![JGPTConfig shared].imageArchiveEnabled) return nil;
    if (!msgWrap || !messageKey.length) return nil;
    // 从 msgWrap 取图片路径（WeChat 消息里图片存在本地沙盒，路径在 m_nsMediaPath 或类似字段）
    JGPTWeChat *w = [JGPTWeChat shared];
    NSString *path = [w imagePathFor:msgWrap];
    if (!path.length) return nil;
    UIImage *img = [UIImage imageWithContentsOfFile:path];
    if (!img) return nil;
    // 压缩到 1280px 长边、JPEG 85%
    UIImage *compressed = [JGPTImageArchive compressToMaxDim:img maxDim:1280 quality:0.85];
    if (!compressed) return nil;
    NSData *data = UIImageJPEGRepresentation(compressed, 0.85);
    if (!data.length) return nil;
    NSString *relPath = [NSString stringWithFormat:@"%@/%@", kImagesDir, messageKey];
    NSString *fullPath = [self.imagesDir stringByAppendingPathComponent:messageKey];
    if ([data writeToFile:fullPath atomically:YES]) {
        JGPTLog(@"[图片存档] %@ → %l KB", messageKey, (long)[data length] / 1024);
        return relPath;
    }
    return nil;
}

+ (UIImage *)compressToMaxDim:(UIImage *)img maxDim:(CGFloat)maxDim quality:(CGFloat)quality {
    CGSize s = img.size;
    CGFloat scale = MIN(1.0, maxDim / MAX(s.width, s.height));
    if (scale >= 1.0) return img;
    CGSize target = CGSizeMake(s.width * scale, s.height * scale);
    UIGraphicsBeginImageContextWithOptions(target, NO, img.scale);
    [img drawInRect:CGRectMake(0, 0, target.width, target.height)];
    UIImage *out = UIGraphicsGetImageFromCurrentImageContext();
    UIGraphicsEndImageContext();
    return out;
}

#pragma mark - 读取旧版描述

- (NSString *)descriptionForMessageKey:(NSString *)messageKey {
    if (!messageKey.length) return nil;
    [self.lock lock];
    NSString *d = self.descs[messageKey];
    [self.lock unlock];
    return d;
}

#pragma mark - 查看窗口

- (NSArray<NSDictionary *> *)allArchivedImages {
    [self.lock lock];
    NSArray *keys = [self.descs allKeys];
    NSMutableDictionary *snapshot = [self.descs copy];
    [self.lock unlock];
    NSMutableArray *out = [NSMutableArray array];
    for (NSString *mk in keys) {
        NSString *imgPath = [self.imagesDir stringByAppendingPathComponent:mk];
        if (![[NSFileManager defaultManager] fileExistsAtPath:imgPath]) continue;
        [out addObject:@{
            @"messageKey": mk,
            @"imagePath": imgPath,
            @"description": snapshot[mk] ?: @"",
        }];
    }
    [out sortUsingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        // 按 messageKey 倒序（新的在前），messageKey 是 svr-<数字>，数字越大越新
        NSString *ka = JGPTString(a[@"messageKey"]);
        NSString *kb = JGPTString(b[@"messageKey"]);
        return [kb compare:ka];
    }];
    return out;
}

@end
