// 测试用 JGPTConfig 内存 shim：真类引 UIKit（经 JGPTCommon）无法在 Mac 直接链，
// 这里只实现 JGPTContextBuilder 用到的成员：shared + contextLines（默认 6）+ includeOwnRepliesInContext（默认 NO）。
// 注意：JGPTConfig.h 里 contextLines / includeOwnRepliesInContext 是「存取器」属性（真类在 .m 里
//       override getter/setter），所以这里 override 存取器而非直接给存储属性赋值，避免与 .h 声明冲突。
// 默认值用 associated object 承载（ARC 下无需声明 ivar）。
#import "JGPTConfig.h"
#import <objc/runtime.h>

static const char kShimCtxKey;

@implementation JGPTConfig
+ (instancetype)shared {
    static JGPTConfig *s; static dispatch_once_t t;
    dispatch_once(&t, ^{ s = [[JGPTConfig alloc] init]; });
    return s;
}
- (NSInteger)contextLines {
    NSNumber *v = objc_getAssociatedObject(self, &kShimCtxKey);
    return v ? [v integerValue] : 6;
}
// 真类 includeOwnRepliesInContext 默认 NO（见 loadDefaults），Builder 默认路径也传 NO，这里保持一致
- (BOOL)includeOwnRepliesInContext { return NO; }
@end
