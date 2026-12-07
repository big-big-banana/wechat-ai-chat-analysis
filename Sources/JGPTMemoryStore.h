#import <Foundation/Foundation.h>
#import "JGPTModels.h"

@class JGPTMemoryOp;

@interface JGPTMemoryStore : NSObject

+ (instancetype)shared;

- (JGPTMemoryNote *)noteFor:(NSString *)wxid;
- (void)saveNote:(JGPTMemoryNote *)note;
- (void)removeNoteFor:(NSString *)wxid;
- (void)removeAll;
- (NSArray<JGPTMemoryNote *> *)allNotes;

- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid;
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid;
// 带消息 ID 的版本：长期记忆「来源消息追溯」需要知道每条历史记录的 messageKey；
// 老的 appendHistory:for: 仍可用（不传 ID），新代码优先用这个。
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid messageKey:(NSString *)messageKey;
- (void)clearHistoryFor:(NSString *)wxid;
- (NSString *)historyTextFor:(NSString *)wxid limit:(NSInteger)limit;
// 只读窗口：取最近 limit 条（不裁剪存储），供上下文构建用；
// limit <= 0 表示取全部。原始记录永不因为窗口/预算被删。
- (NSArray<NSDictionary *> *)recentHistoryFor:(NSString *)wxid limit:(NSInteger)limit;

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

// 旧版 JGPTMemoryNote → 保守转成低置信度 JGPTMemoryItem（幂等，可重复执行；不删原 Note，只新增）
- (void)migrateLegacyNoteForChatID:(NSString *)chatID;

@end
