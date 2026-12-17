#import <Foundation/Foundation.h>
#import "JGPTModels.h"

@interface JGPTEngine : NSObject

+ (instancetype)shared;

// 收到消息后触发：判断 + 起草 + 记忆更新（含 #画图 / #视频 指令）
- (void)handleIncoming:(id)msgWrap;
// chatName 是 AsyncOnAddMsg:MsgWrap: 的第一个参数：群聊时是群 ID，
// 私聊时是对方 wxid。传进来才不会把群消息当成私聊处理。
- (void)handleIncoming:(id)msgWrap chatName:(NSString *)chatName;

// 重新生成建议回复
- (void)regenerate:(JGPTJudgeResult *)result completion:(void (^)(JGPTJudgeResult *))completion;

// 发送第 index 条建议
- (BOOL)sendReplyAtIndex:(NSInteger)index of:(JGPTJudgeResult *)result;

// 媒体指令
- (BOOL)handleMediaCommand:(NSString *)text chat:(NSString *)chat replyTo:(NSString *)replyTo;

// 长按单条消息 → 只分析这一条（不自动回复、不受会话开关限制）
- (void)analyzeMessage:(id)msgWrap chat:(NSString *)chat;
// 这条消息是否是手动分析过的（内嵌卡据此显示，不看会话开关）
- (BOOL)isManualMessageKey:(NSString *)key;
// 第三阶段 3.1/3.2：按时间片回填长期记忆（reextract）。
// 复用 JGPTMemoryExtractor，但窗口限定在 [fromTime, toTime]（时间戳为 0 视为未知，
// 只在 fromTime==0 时才纳入），供导入历史后把「这段时间」的记忆补上，不是全量重提。
- (void)reextractMemoriesForChat:(NSString *)chat
                        fromTime:(NSTimeInterval)fromTime
                          toTime:(NSTimeInterval)toTime
                      completion:(void (^)(NSInteger opsCount, NSError *error))completion;
// 第三阶段 3.2（2.10.2）：手动「全量分批记忆回填」。
// 与自动增量（上面那条 / extractAndStoreLongTermMemoriesForChat）完全解耦：
//   - 全量：从最早一条历史开始，from=0，包含 timestamp 缺失/为 0 的旧数据；
//   - 分批：默认 200 条/批 + Token 预算，超出自动拆批；不硬顶总历史条数；
//   - 断点续跑：进度水位独立存 memory_backfill.json，支持暂停/恢复/取消；
//   - 幂等：候选仍走 JGPTMemoryResolver，重复执行不会重复插入旧记忆。
// 返回 (batchesDone, totalMessages, finished, cancelled, error)。
- (void)reextractAllForChat:(NSString *)chat
                    progress:(void (^)(NSString *chat, NSDictionary *progressInfo))progress
                  completion:(void (^)(NSString *chat, NSDictionary *progressInfo, BOOL finished, BOOL cancelled, NSError *error))completion;

// 点消息 → 手动收起/恢复这条消息下的分析卡（折叠）
- (BOOL)isCollapsedMessageKey:(NSString *)key;
- (void)toggleCollapsedMessageKey:(NSString *)key;

// 本地兜底判断
- (JGPTJudgeResult *)localJudge:(NSString *)text chat:(NSString *)chat;

- (JGPTJudgeResult *)cachedResultFor:(NSString *)chat;
// 最近一次分析结果（不管哪个会话），聊天页用来兜底显示
- (JGPTJudgeResult *)latestResult;
- (JGPTJudgeResult *)cachedResultForMessage:(NSString *)messageKey;
- (void)cacheResult:(JGPTJudgeResult *)result;
- (NSString *)lastChatID;

@end
