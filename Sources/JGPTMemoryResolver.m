#import "JGPTMemoryResolver.h"

// 只有同会话、同类型、同证据性质且内容相同或明确包含的记录才自动合并。
static BOOL XMSameTopic(JGPTMemoryItem *a, JGPTMemoryItem *b) {
    if (a.type != b.type || ![a.chatID isEqual:b.chatID]) return NO;
    BOOL aInference = a.isModelInference || a.type == JGPTMemoryTypeInference;
    BOOL bInference = b.isModelInference || b.type == JGPTMemoryTypeInference;
    if (aInference != bInference) return NO;
    NSString *x = a.content.lowercaseString, *y = b.content.lowercaseString;
    if (!x.length || !y.length) return NO;
    return [x isEqualToString:y] || (x.length >= 3 && [y containsString:x]) || (y.length >= 3 && [x containsString:y]);
}

// 说法是否"相反/冲突"（同一主题但内容对立）—— 简化判断：
// 一方带否定词（不/别/没有/不喜）另一方不带，且是同一关键词，视为冲突。
static BOOL XMContradict(JGPTMemoryItem *a, JGPTMemoryItem *b) {
    NSArray *negWords = @[@"不喜", @"不喜欢", @"没有", @"不", @"别", @"讨厌", @"戒", @"不再"];
    NSString *x = [a.content lowercaseString];
    NSString *y = [b.content lowercaseString];
    // 只有"开头"的否定词才算对立（「不喜欢」 vs 「喜欢」），
    // 中间/结尾出现的否定词（「不加糖」里的"不"）通常是限定语，不是对立，避免误判。
    BOOL xNeg = NO, yNeg = NO;
    for (NSString *w in negWords) {
        if ([x hasPrefix:w]) xNeg = YES;
        if ([y hasPrefix:w]) yNeg = YES;
    }
    return xNeg != yNeg; // 只有开头否定词状态不一致，才算真正的"喜欢 vs 不喜欢"对立
}

@implementation JGPTMemoryResolver

+ (NSArray<JGPTMemoryOp *> *)resolveCandidate:(JGPTMemoryItem *)candidate
                               relatedMemories:(NSArray<JGPTMemoryItem *> *)related {
    NSMutableArray *ops = [NSMutableArray array];
    BOOL handled = NO;

    for (JGPTMemoryItem *existing in related) {
        if (existing.status != JGPTMemoryStatusActive) continue; // 只对当前有效的记忆做冲突判断
        if (!XMSameTopic(candidate, existing)) continue;

        if (XMContradict(candidate, existing)) {
            // 事实冲突：不静默覆盖，两边都标 disputed，等人工/后续证据
            JGPTMemoryOp *op = [JGPTMemoryOp new];
            op.op = JGPTMemoryOpMarkDisputed;
            op.target = existing;
            op.replacement = candidate;
            op.reason = [NSString stringWithFormat:@"说法冲突：旧『%@』 vs 新『%@』", existing.content, candidate.content];
            [ops addObject:op];
            handled = YES;
            break;
        }

        // 同主题、说法一致（或新说法更具体/更精确）→ 替代：旧版保留（superseded），新版顶上
        BOOL newerOrEqual = candidate.updatedAt >= existing.updatedAt;
        if (newerOrEqual && (candidate.confidence >= existing.confidence)) {
            JGPTMemoryOp *op = [JGPTMemoryOp new];
            op.op = JGPTMemoryOpSupersede;
            op.target = existing;
            op.replacement = candidate;
            op.reason = [NSString stringWithFormat:@"新信息替代旧信息：『%@』", candidate.content];
            [ops addObject:op];
            handled = YES;
            break;
        }
    }

    if (!handled) {
        JGPTMemoryOp *op = [JGPTMemoryOp new];
        op.op = JGPTMemoryOpAdd;
        op.target = candidate;
        op.reason = candidate.isModelInference ? @"新推断" : @"新事实";
        [ops addObject:op];
    }

    return ops;
}

@end
