#import "JGPTMemoryResolver.h"
#import "JGPTCommon.h"

// 判断两条记忆是否"同一个主题"（同类型 + 内容高度重叠）。
// 用简单关键词重叠度判断，不引入新的语义相似度依赖（本阶段约束：不引入未经验证的大型依赖）。
static BOOL XMSameTopic(JGPTMemoryItem *a, JGPTMemoryItem *b) {
    if (a.type != b.type) return NO;
    // 内容完全一致或高度包含 → 同一个主题
    NSString *x = [a.content lowercaseString];
    NSString *y = [b.content lowercaseString];
    if ([x isEqualToString:y]) return YES;
    if ([x containsString:y] && y.length >= 3) return YES;
    if ([y containsString:x] && x.length >= 3) return YES;
    // 简单按字符集重叠度（粗略，够用来区分"同一件事的不同说法"和"完全不相关的事"）
    NSMutableSet *xa = [NSMutableSet set];
    for (NSUInteger i = 0; i < x.length; i++) {
        unichar c = [x characterAtIndex:i];
        if (c > 127) [xa addObject:@(c)]; // 只看非 ASCII 字符（中文），避免被标点干扰
    }
    NSMutableSet *ya = [NSMutableSet set];
    for (NSUInteger i = 0; i < y.length; i++) {
        unichar c = [y characterAtIndex:i];
        if (c > 127) [ya addObject:@(c)];
    }
    NSMutableSet *inter = [xa mutableCopy];
    [inter intersectSet:ya];
    if (inter.count < 4) return NO; // 重叠太少，不算同一主题
    return inter.count / (CGFloat)MAX(1, MIN(xa.count, ya.count)) > 0.6;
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

    // 关键约束：模型推断不允许自动升级为事实 —— 如果 candidate 是推断类，
    // 且它"替代"了一个事实类记忆，这是不允许的，改成并存的推断，不动原事实
    NSMutableArray *fixed = [NSMutableArray array];
    for (JGPTMemoryOp *op in ops) {
        if (op.op == JGPTMemoryOpSupersede && candidate.isModelInference && !op.replacement.isModelInference) {
            // 推断类 candidate 不应该"替代"事实类，降级成普通新增（并存，不覆盖）
            JGPTMemoryOp *op2 = [JGPTMemoryOp new];
            op2.op = JGPTMemoryOpAdd;
            op2.target = candidate;
            op2.reason = [op.reason stringByAppendingString:@"（推断不替代事实，改为并存）"];
            [fixed addObject:op2];
            JGPTLog(@"[长期记忆] 拒绝推断替代事实：%@ 不是新推断不该顶掉旧事实", candidate.content);
        } else if (op.op == JGPTMemoryOpSupersede && op.replacement.isModelInference && !candidate.isModelInference) {
            // 反向同理（一般不会走到这里，candidate 是新的，replacement 就是它自己，保险起见）
            JGPTMemoryOp *op2 = [JGPTMemoryOp new];
            op2.op = JGPTMemoryOpAdd;
            op2.target = candidate;
            op2.reason = [op.reason stringByAppendingString:@"（推断不替代事实，改为并存）"];
            [fixed addObject:op2];
        } else {
            [fixed addObject:op];
        }
    }

    return fixed;
}

@end
