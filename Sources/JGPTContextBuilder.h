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

// 显式控制「最近对话」窗口里要不要包含我自己发出去的（含自动回复）消息：
// 默认跟随 JGPTConfig.includeOwnRepliesInContext（默认 NO，即不包含）；
// 自动回复/换一批（regenerate）需要"接着我刚才说的继续"，显式传 YES 覆盖默认。
// 完整版（含长期记忆模式 + 是否包含自己的回复，全都要显式指定时用这个）
+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task
                         currentMessage:(NSString *)currentMessage
                                 chatID:(NSString *)chatID
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget
                        longTermMemoryMode:(JGPTLongTermMemoryMode)mode
                     includeOwnReplies:(BOOL)includeOwnReplies;

// 完整分析任务（未来的深度复盘 / 多年关系梳理）：把全部当前有效记忆（事实 + 推断分组）带进去
+ (JGPTContextPackage *)packageForFullAnalysis:(NSString *)currentMessage
                                          chatID:(NSString *)chatID
                                       windowLines:(NSInteger)windowLines;

@end
