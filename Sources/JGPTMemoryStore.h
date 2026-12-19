#import <Foundation/Foundation.h>
#import "JGPTModels.h"

@class JGPTMemoryOp;

@interface JGPTMemoryStore : NSObject

+ (instancetype)shared;

- (JGPTMemoryNote *)noteFor:(NSString *)wxid;
- (void)saveNote:(JGPTMemoryNote *)note;
- (BOOL)removeNoteFor:(NSString *)wxid;
- (BOOL)removeAll;
- (NSArray<JGPTMemoryNote *> *)allNotes;

- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid;
- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid account:(NSString *)account includeUnbound:(BOOL)includeUnbound;
- (BOOL)historyHasUnverifiedAccountForChat:(NSString *)wxid account:(NSString *)account;
// 自动提取的独立幂等进度：身份包含原文版本，历史前插不会被跳过。
+ (NSString *)extractionIdentityForEntry:(NSDictionary *)entry;
+ (NSDictionary *)nextExtractionBatch:(NSArray<NSDictionary *> *)history processed:(NSSet<NSString *> *)processed maxMessages:(NSUInteger)maxMessages characterBudget:(NSUInteger)budget;
// 完整历史（不做窗口裁剪），供「长期记忆提取」「完整分析」这类任务用
- (NSArray<NSDictionary *> *)fullHistoryFor:(NSString *)wxid;
- (NSArray<NSString *> *)chatIDsWithHistory;
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid;
// 带消息 ID 的版本：长期记忆「来源消息追溯」需要知道每条历史记录的 messageKey；
// 老的 appendHistory:for: 仍可用（不传 ID），新代码优先用这个。
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid messageKey:(NSString *)messageKey;
// 第三阶段 3.1：有序批量入库。入参 entries 的格式同 historyLogEntryFor:（含 messageKey / role /
// content / timestamp），内部按 timestamp 升序插入（无 timestamp 的追加到末尾），
// 同时按 messageKey 去重——同一条消息经导出器 / 导入器 / 实时 hook 多次投递只入库一次。
// 返回值 = 本次真正新入库的条数（去重跳过的不算），供进度 / 水位展示。
- (NSInteger)insertHistoryEntries:(NSArray<NSDictionary *> *)entries for:(NSString *)wxid;
// 第三阶段 3.2（2.10.6）：把某会话已存历史整段按 timestamp 升序重排（无时间戳的排最后），
// 修复早期「拉取从新到旧 append 导致数组时间乱序」的问题；返回是否真的改了顺序。
- (BOOL)resortHistoryFor:(NSString *)wxid;
- (void)clearHistoryFor:(NSString *)wxid;
- (NSString *)historyTextFor:(NSString *)wxid limit:(NSInteger)limit;
// 只读窗口：取最近 limit 条（不裁剪存储），供上下文构建用；
// limit <= 0 表示取全部。原始记录永不因为窗口/预算被删。
- (NSArray<NSDictionary *> *)recentHistoryFor:(NSString *)wxid limit:(NSInteger)limit;
// P3.3：原文回溯。按 messageKey 反查原始消息 entry（可能多条，返回全部命中）。
// 用于「检索到记忆 → 用 sourceMessageIds 找到原始消息」；不存在的 key 不返回（由调用方判 sourceVerified）。
- (NSArray<NSDictionary *> *)historyEntriesForMessageKeys:(NSArray<NSString *> *)keys chat:(NSString *)wxid;
- (BOOL)hasCompleteSourcesForItem:(JGPTMemoryItem *)item;
// 记录一条消息进历史（任意类型，不只是文字；内部已带 messageKey 去重，
// 同一条消息经多个 hook 投递也不会重复入库）。entry 的格式见 JGPTWeChat.historyLogEntryFor:
- (void)logHistoryEntry:(NSDictionary *)entry forChat:(NSString *)wxid;

// 节流：同一个会话 120 秒内只允许总结一次
- (BOOL)shouldSummarize:(NSString *)wxid;

// —— 长期记忆（结构化，区别于上面 JGPTMemoryNote 的整段摘要） ——

// 查询
- (JGPTMemoryItem *)itemWithId:(NSString *)memoryId;
- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID;
- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID type:(JGPTMemoryType)type;
- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID status:(JGPTMemoryStatus)status;
- (NSArray<JGPTMemoryItem *> *)itemsForChatID:(NSString *)chatID fromTime:(NSTimeInterval)from toTime:(NSTimeInterval)to;
// 来源消息追溯：哪些记忆是从这条消息提取出来的
- (NSArray<JGPTMemoryItem *> *)itemsWithSourceMessageId:(NSString *)messageKey chatID:(NSString *)chatID;
// 只返回「当前有效」视图：status==active（superseded/expired 的旧版本保留在库里，但不出现在这里）
- (NSArray<JGPTMemoryItem *> *)activeItemsForChatID:(NSString *)chatID;

// 写入：一次性原子应用一组操作（要么全成功落盘，要么全失败回滚），
// 带重复写入保护（同一个 memoryId 不允许插入两次）
- (BOOL)applyMemoryOps:(NSArray<JGPTMemoryOp *> *)ops;

// 第三阶段 3.2（2.10.3）：分类型计数版。逐 op 落库，单条校验失败只跳过该条、不影响其它，
// resultsOut 里按类型回传实际写入数量（Add=新增 / Update=更新 / Supersede=替代 / MarkDisputed=争议），
// 并附 skipped（被跳过的条数）与 allOk（是否全部成功）。供「重新提取」进度实时显示。
- (BOOL)applyMemoryOps:(NSArray<JGPTMemoryOp *> *)ops
              resultsOut:(NSMutableDictionary<NSString *, NSNumber *> *)resultsOut;

// 用户显式移除单条提取结果；保留本地删除标记以阻止相同证据重放，不改消息或相处笔记。
// 不是彻底忘记原文；原始聊天仍依照其独立授权可检索。
- (BOOL)deleteItem:(NSString *)memoryId chatID:(NSString *)chatID;

// 旧版 JGPTMemoryNote → 保守转成低置信度 JGPTMemoryItem（幂等，可重复执行；不删原 Note，只新增）
- (void)migrateLegacyNoteForChatID:(NSString *)chatID;

@end
