#import <Foundation/Foundation.h>

@interface JGPTProbe : NSObject
// 枚举微信消息/联系人相关类的方法表，落盘到 Documents/WeChatAIAnalysis/probe_msgmgr.txt。
// 只读（class_copyMethodList / ivar），绝不调用任何被探测对象的方法。
+ (void)run;
// P0（第三阶段 3.0）：在 App 内生成同样的方法表文本（不依赖磁盘），供设置页「诊断」直接查看/复制。
// 同步调用，纯 objc runtime 只读；返回空串表示类表不可用。
+ (NSString *)dumpText;
@end
