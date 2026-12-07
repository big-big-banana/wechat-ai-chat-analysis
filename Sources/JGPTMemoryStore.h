#import <Foundation/Foundation.h>
#import "JGPTModels.h"

@interface JGPTMemoryStore : NSObject

+ (instancetype)shared;

- (JGPTMemoryNote *)noteFor:(NSString *)wxid;
- (void)saveNote:(JGPTMemoryNote *)note;
- (void)removeNoteFor:(NSString *)wxid;
- (void)removeAll;
- (NSArray<JGPTMemoryNote *> *)allNotes;

- (NSArray<NSDictionary *> *)historyFor:(NSString *)wxid;
- (void)appendHistory:(NSArray<NSDictionary *> *)messages for:(NSString *)wxid;
- (void)clearHistoryFor:(NSString *)wxid;
- (NSString *)historyTextFor:(NSString *)wxid limit:(NSInteger)limit;
// 只读窗口：取最近 limit 条（不裁剪存储），供上下文构建用；
// limit <= 0 表示取全部。原始记录永不因为窗口/预算被删。
- (NSArray<NSDictionary *> *)recentHistoryFor:(NSString *)wxid limit:(NSInteger)limit;

// 节流：同一个会话 120 秒内只允许总结一次
- (BOOL)shouldSummarize:(NSString *)wxid;

@end
