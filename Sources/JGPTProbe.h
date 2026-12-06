#import <Foundation/Foundation.h>

@interface JGPTProbe : NSObject
// 枚举微信消息/联系人相关类的方法表，落盘到 Documents/WeChatAIAnalysis/probe_msgmgr.txt。
// 只读（class_copyMethodList / ivar），绝不调用任何被探测对象的方法。
+ (void)run;
@end
