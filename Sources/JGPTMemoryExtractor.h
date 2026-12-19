#import <Foundation/Foundation.h>
#import "JGPTModels.h"
#import "JGPTConfig.h"

// 记忆提取器：从一段新增对话里找出「值得长期记住」的候选（人物/事件/偏好/承诺/状态变化/推断）。
// 只产出候选（NSArray<JGPTMemoryItem *>），不直接写数据库 —— 是否入库、和已有记忆怎么冲突，
// 交给 JGPTMemoryResolver 决定，最后才由 JGPTMemoryStore 落库。
//
// 提取靠一次模型调用（走现有 JGPTClient，不引入新的模型依赖）；模型说「没有可提取的」就返回空数组，
// 不会强行编造。无法确认的信息一律不产出（宁缺勿滥）。
@interface JGPTMemoryExtractor : NSObject

// transcript：带 role/content/messageKey 的历史记录（见 JGPTMemoryStore appendHistory:for:messageKey:）
+ (void)extractFromTranscript:(NSArray<NSDictionary *> *)transcript
                       chatID:(NSString *)chatID
                     existing:(NSArray<JGPTMemoryItem *> *)existingActiveMemories
                   completion:(void (^)(NSArray<JGPTMemoryItem *> *candidates, NSError *error))completion;

+ (void)extractFromTranscript:(NSArray<NSDictionary *> *)transcript chatID:(NSString *)chatID
                     existing:(NSArray<JGPTMemoryItem *> *)existingActiveMemories
                        guard:(JGPTRequestGuard)guard
                   completion:(void (^)(NSArray<JGPTMemoryItem *> *candidates, NSError *error))completion;

@end
