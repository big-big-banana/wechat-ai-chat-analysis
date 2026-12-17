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

// P4.3：查询驱动的统一上下文构建入口（只实现 Builder 层，不接入任何生产分析入口）。
// 把「最近对话窗口 + P3 查询理解 + P3 历史检索 + 结构化长期记忆 + 检索来源/时间」
// 组织进同一个 JGPTContextPackage，供 P4.4 Prompt 组装消费。
//
// 语义约定（与本阶段红线一致）：
//  - queryText 可为空/纯标点：跳过检索，仍构建最近窗口（contextSource=RecentWindow），绝不因查询失败而构建失败。
//  - referenceTime：相对时间解析的基准。调用方必须显式传入「提问时刻」；传 <=0 时用当前时刻兜底
//    （仍不冒充消息发送时间）。时区固定 Asia/Shanghai。
//  - 查询理解走 P3 规则模式（同步、无模型依赖）；模型版自动回落规则，绝不假装语义。
//  - 检索调用 JGPTSearchIndex.search:（关键词 + 时间 + 记忆三个 backend）。
//    queryUnderstanding / searchIndex 均以 id 传入，保持本头文件不引入 P3 类型头（只依赖 JGPTContextPackage.h）；
//    实际类型是 JGPTQueryUnderstanding / JGPTSearchIndex，由调用方保证。
//  - Hybrid：保留最近窗口原始消息 + 把窗口外、按稳定 messageKey 去重后的检索结果放进 searchedResults；
//    不改变原始历史顺序，不伪造时间/来源。
//  - P4.4：tokenBudget 实际参与组装：<=0 保持旧行为（不裁剪）；>0 按保留优先级（检索>长期记忆>近期窗口）
//    裁剪当前 pkg 的副本视图并重算 tokenEstimate；最小必要内容（currentMessage + 笔记摘要）始终保留；
//    仍放不下时置 pkg.budgetShortfall=YES（不伪造、不静默丢必要内容）。不修改原始数据库/记忆/消息对象。
//
// 返回完整的 JGPTContextPackage（contextSource 按真实构建路径设置）。
+ (JGPTContextPackage *)packageForAnalysis:(NSString *)text
                                   chatID:(NSString *)chatID
                               messageKey:(NSString *)key
                            referenceTime:(NSTimeInterval)referenceTime
                              windowLines:(NSInteger)windowLines
                              tokenBudget:(NSInteger)tokenBudget
                       longTermMemoryMode:(JGPTLongTermMemoryMode)mode;

+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              queryUnderstanding:(id)queryUnderstanding
                                   searchIndex:(id)searchIndex
                               windowLines:(NSInteger)windowLines
                                tokenBudget:(NSInteger)tokenBudget;

// P4.5 补充修正：带「长期记忆模式」的查询驱动入口（供 regenerate/换一批 用 Full 语义）。
//   其余语义与上面 7 参版一致（统一检索 + 去重 + 时间语义 + Token 预算）；
//   longTermMemoryMode 决定长期记忆进上下文的方式（Compact / Full / None），
//   使「换一批可保留 Full 长期记忆」而「手动/自动默认 Compact」的策略互不影响。
+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              queryUnderstanding:(id)queryUnderstanding
                                   searchIndex:(id)searchIndex
                               windowLines:(NSInteger)windowLines
                                tokenBudget:(NSInteger)tokenBudget
                         longTermMemoryMode:(JGPTLongTermMemoryMode)longTermMemoryMode;

// 便捷封装：内部自建 JGPTQueryUnderstanding（规则模式）与 JGPTSearchIndex（关键词+时间+记忆），
// 等价于上面那个完整版。供调用方不想自己拿 P3 对象时用。
+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget;

@end
