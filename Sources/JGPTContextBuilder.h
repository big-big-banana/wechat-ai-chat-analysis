#import <Foundation/Foundation.h>
#import "JGPTContextPackage.h"

@class JGPTJudgeResult;

// 上下文构建统一入口：
// 引擎（自动 / 手动 / 重新生成）只调这里，不自己拼历史字符串、不直接读 JGPTMemoryStore。
// 负责：取多长窗口、当前消息与历史去重、Token 预算裁剪、按任务类型组织字段。
@interface JGPTContextBuilder : NSObject

// 常规判断 + 起草用：windowLines <= 0 时用 JGPTConfig.contextLines（旧配置项语义不变，
// 但现在只是「读多少条」而不是「存多少条」，存储层不再截断）
+ (JGPTContextPackage *)packageForJudge:(NSString *)currentMessage
                                  chatID:(NSString *)chatID
                                  windowLines:(NSInteger)windowLines;

// 在判断结果之上叠加起草（建议回复）任务上下文
+ (JGPTContextPackage *)packageForDraft:(JGPTJudgeResult *)result
                                 chatID:(NSString *)chatID
                               windowLines:(NSInteger)windowLines;

// 记忆增量更新：需要一段连续 transcript（不做单条突出显示）
+ (JGPTContextPackage *)packageForMemoryUpdate:(NSString *)chatID
                                    windowLines:(NSInteger)windowLines;

// 通用：Token 预算（0 表示不限制，纯按窗口条数取；>0 时会在窗口条数基础上再按预算截短）
+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task
                         currentMessage:(NSString *)currentMessage
                                 chatID:(NSString *)chatID
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget;

// 完整分析任务（未来的深度复盘 / 多年关系梳理）：把全部当前有效记忆（事实 + 推断分组）带进去
+ (JGPTContextPackage *)packageForFullAnalysis:(NSString *)currentMessage
                                          chatID:(NSString *)chatID
                                       windowLines:(NSInteger)windowLines;

@end
