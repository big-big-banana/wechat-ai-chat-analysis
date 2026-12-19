#import <Foundation/Foundation.h>
#import "JGPTModels.h"

// 记忆冲突处理器：给一条候选记忆 + 同会话的相关活跃记忆，
// 判断是 新增 / 更新 / 替代 / 标记争议，产出 JGPTMemoryOp（不直接改数据库，只产出指令）。
// 原则：
//  - 事实和推断严格分开，推断（type==Inference）永远不能"升级"成事实（type!=Inference）
//  - 冲突（同一类型同一主题，说法相反）不静默覆盖，标 disputed，保留两版
//  - 替代（同一类型同一主题，说法一致但更新/更精确）：旧版标 superseded 保留，不删
@interface JGPTMemoryResolver : NSObject
// 校验模型候选的操作分类及完整主要来源。nil 表示候选不满足证据契约。
+ (NSDictionary *)verifiedPrimaryEvidenceForCandidate:(NSDictionary *)candidate transcript:(NSArray<NSDictionary *> *)transcript;

+ (NSArray<JGPTMemoryOp *> *)resolveCandidates:(NSArray<JGPTMemoryItem *> *)candidates relatedMemories:(NSArray<JGPTMemoryItem *> *)related;

+ (NSArray<JGPTMemoryOp *> *)resolveCandidate:(JGPTMemoryItem *)candidate
                               relatedMemories:(NSArray<JGPTMemoryItem *> *)related;

@end
