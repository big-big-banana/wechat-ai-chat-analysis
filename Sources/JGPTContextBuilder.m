#import "JGPTContextBuilder.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"

// 粗略估算：中文约 1 字 ≈ 1.5 token，英文 4 字母 ≈ 1 token。
// 这里只做预算裁剪的粗判断，不做精确 tokenizer（本阶段不引入新依赖）。
static NSInteger XMTokenEstimate(NSString *s) {
    if (!s.length) return 0;
    return (NSInteger)(s.length * 1.5);
}

// 历史里最近一条如果和「当前消息」完全一致（含角色），说明历史已经含了当前消息，
// 需要剔除，避免 Prompt 里同一句话出现两次。
static NSArray<NSDictionary *> *XMDedupeTrailingCurrentMessage(NSArray<NSDictionary *> *history, NSString *currentMessage) {
    if (!currentMessage.length || !history.count) return history;
    NSDictionary *last = history.lastObject;
    if (![last isKindOfClass:[NSDictionary class]]) return history;
    NSString *content = JGPTString(last[@"content"]);
    if ([content isEqualToString:currentMessage]) {
        return [history subarrayWithRange:NSMakeRange(0, history.count - 1)];
    }
    return history;
}

// 按配置过滤掉「我自己发出去的」消息（role==assistant，含自动回复）：
// 分析"对方刚发来的这条"时，默认不该把我之前回过什么也塞进去（会干扰判断、也违背直觉）；
// 只有自动回复/换一批那种"接着我刚才的话继续"的场景才会显式关掉这个过滤。
static NSArray<NSDictionary *> *XMFilterOutAssistantMessagesIfNeeded(NSArray<NSDictionary *> *lines, BOOL includeOwnReplies) {
    if (includeOwnReplies) return lines;
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *m in lines) {
        NSString *role = JGPTString(m[@"role"]);
        if ([role isEqualToString:@"assistant"]) continue;
        [out addObject:m];
    }
    return out;
}

static NSString *XMFormatHistoryLines(NSArray<NSDictionary *> *lines) {
    if (!lines.count) return @"";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *m in lines) {
        NSString *role = [JGPTString(m[@"role"]) isEqualToString:@"assistant"] ? @"我" : @"对方";
        NSString *text = JGPTString(m[@"content"]);
        if (text.length) [out addObject:[NSString stringWithFormat:@"%@：%@", role, text]];
    }
    return [out componentsJoinedByString:@"\n"];
}

@implementation JGPTContextBuilder

+ (JGPTContextPackage *)packageForJudge:(NSString *)currentMessage chatID:(NSString *)chatID windowLines:(NSInteger)windowLines {
    JGPTConfig *c = [JGPTConfig shared];
    if (windowLines <= 0) windowLines = c.contextLines;
    if (windowLines < 0) windowLines = 0;
    return [self packageForTask:JGPTContextTaskJudge currentMessage:currentMessage chatID:chatID windowLines:windowLines tokenBudget:0];
}

+ (JGPTContextPackage *)packageForDraft:(JGPTJudgeResult *)result chatID:(NSString *)chatID windowLines:(NSInteger)windowLines {
    // 起草任务：历史窗口不变，但「当前消息」用的是 result.sourceText（要回的那条），
    // 判断字段（intent/action/strategy/humanRead）不走 history 通道，
    // 由 JGPTPrompts.draftPromptWithPackage: 直接读 result，避免和历史重复。
    JGPTContextPackage *p = [self packageForJudge:result.sourceText chatID:chatID windowLines:windowLines];
    p.taskType = JGPTContextTaskDraft;
    return p;
}

+ (JGPTContextPackage *)packageForMemoryUpdate:(NSString *)chatID windowLines:(NSInteger)windowLines {
    // 记忆更新：需要一段连续 transcript，不做单条「当前消息」突出显示
    return [self packageForTask:JGPTContextTaskMemory currentMessage:nil chatID:chatID windowLines:windowLines tokenBudget:0];
}

+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task
                         currentMessage:(NSString *)currentMessage
                                 chatID:(NSString *)chatID
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget {
    return [self packageForTask:task currentMessage:currentMessage chatID:chatID windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:JGPTLongTermMemoryModeCompact includeOwnReplies:[JGPTConfig shared].includeOwnRepliesInContext];
}

+ (JGPTContextPackage *)packageForFullAnalysis:(NSString *)currentMessage
                                          chatID:(NSString *)chatID
                                       windowLines:(NSInteger)windowLines {
    return [self packageForTask:JGPTContextTaskJudge currentMessage:currentMessage chatID:chatID windowLines:windowLines tokenBudget:0 longTermMemoryMode:JGPTLongTermMemoryModeFull includeOwnReplies:[JGPTConfig shared].includeOwnRepliesInContext];
}

+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task
                         currentMessage:(NSString *)currentMessage
                                 chatID:(NSString *)chatID
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget
                        longTermMemoryMode:(JGPTLongTermMemoryMode)mode {
    return [self packageForTask:task currentMessage:currentMessage chatID:chatID windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:mode includeOwnReplies:[JGPTConfig shared].includeOwnRepliesInContext];
}

// 真正组装上下文包的地方：窗口条数 / Token 预算 / 长期记忆模式 / 是否含自己的回复 都在这里决策
+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task
                         currentMessage:(NSString *)currentMessage
                                 chatID:(NSString *)chatID
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget
                        longTermMemoryMode:(JGPTLongTermMemoryMode)mode
                     includeOwnReplies:(BOOL)includeOwnReplies {
    JGPTContextPackage *pkg = [[JGPTContextPackage alloc] init];
    pkg.chatID = chatID;
    pkg.currentMessage = currentMessage;
    pkg.taskType = task;
    pkg.budgetTokens = tokenBudget;

    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSArray<NSDictionary *> *raw = [store recentHistoryFor:chatID limit:windowLines];
    pkg.rawHistoryCount = (NSInteger)raw.count;

    NSArray<NSDictionary *> *deduped = XMDedupeTrailingCurrentMessage(raw, currentMessage);
    pkg.currentMessageWasDeduplicated = deduped.count < raw.count;

    // 按配置过滤掉"我自己发出去的"消息（默认过滤，除非显式要求保留）
    deduped = XMFilterOutAssistantMessagesIfNeeded(deduped, includeOwnReplies);

    // Token 预算：只在给了预算时做二次裁剪（按最新优先，从老往新截掉超预算的部分）
    if (tokenBudget > 0 && deduped.count > 0) {
        // 语义：总预算包含当前消息 + note 摘要的余量，剩下才分给历史；
        // 从最新一条往前贪心装，装不下就停（保留最新，丢弃最旧）。
        NSInteger reserve = XMTokenEstimate(currentMessage) + 400; // 当前消息 + note 摘要的余量
        NSInteger budgetForHistory = tokenBudget - reserve;
        if (budgetForHistory <= 0) {
            // 预算连当前消息+note 都不够，历史直接不放进去了（只留一条最新的作为兜底，避免全空）
            deduped = @[deduped.lastObject];
        } else {
            NSMutableArray *kept = [NSMutableArray array];
            NSInteger used = 0;
            BOOL newestKept = NO;
            for (NSInteger i = (NSInteger)deduped.count - 1; i >= 0; i--) {
                NSDictionary *m = deduped[i];
                NSInteger cost = XMTokenEstimate(JGPTString(m[@"content"])) + 4; // 角色前缀开销
                if (!newestKept || used + cost <= budgetForHistory) {
                    [kept insertObject:m atIndex:0];
                    used += cost;
                    newestKept = YES;
                } else {
                    break; // 已经放不下，且最新一条必然已保留（第一条 i 就是最新的）
                }
            }
            deduped = kept.count ? kept : @[deduped.lastObject];
        }
    }

    pkg.history = XMFormatHistoryLines(deduped);
    pkg.memoryNote = [store noteFor:chatID];

    // 长期记忆按任务类型分层，避免"所有记忆无差别塞进每一次 Prompt"：
    // 默认用调用方传进来的 mode（Judge/Draft 通常是 Compact，Full 分析任务用 Full）；
    // 但 Memory 任务本身就是在"更新"记忆，无论请求哪种模式都强制 None，不能拿旧记忆喂自己
    pkg.longTermMemoryMode = (task == JGPTContextTaskMemory) ? JGPTLongTermMemoryModeNone : mode;

    if (pkg.longTermMemoryMode != JGPTLongTermMemoryModeNone) {
        NSArray<JGPTMemoryItem *> *active = [store activeItemsForChatID:chatID];
        NSMutableArray *facts = [NSMutableArray array];
        NSMutableArray *inferences = [NSMutableArray array];
        for (JGPTMemoryItem *m in active) {
            if (m.isModelInference) [inferences addObject:m];
            else [facts addObject:m];
        }
        // 事实类按置信度从高到低排，再按类型优先级（Profile > Preference > State > Event）
        [facts sortUsingComparator:^NSComparisonResult(JGPTMemoryItem *a, JGPTMemoryItem *b) {
            if (a.confidence != b.confidence) return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
            static NSInteger priorities[] = {0, 1, 4, 2, 3, 5}; // Profile, Preference, Event, Promise, State, Inference（Inference 不会进 facts）
            NSInteger pa = priorities[a.type < 6 ? a.type : 5];
            NSInteger pb = priorities[b.type < 6 ? b.type : 5];
            if (pa != pb) return pa < pb ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        if (pkg.longTermMemoryMode == JGPTLongTermMemoryModeCompact) {
            NSMutableArray *filtered = [NSMutableArray array];
            for (JGPTMemoryItem *m in facts) {
                if (m.confidence >= 0.7) [filtered addObject:m];
                if (filtered.count >= 5) break; // 实时任务只给 5 条高置信事实，不把库里的旧账全翻出来
            }
            facts = filtered;
            [inferences removeAllObjects]; // 实时回复不需要"模型感觉"这一层，避免干扰判断
        }
        pkg.longTermMemories = facts;
        pkg.longTermInferences = inferences;
    } else {
        pkg.longTermMemories = @[];
        pkg.longTermInferences = @[];
    }

    pkg.tokenEstimate = XMTokenEstimate(pkg.history)
                      + XMTokenEstimate(pkg.currentMessage)
                      + XMTokenEstimate([pkg.memoryNote brief] ?: @"");
    for (JGPTMemoryItem *m in pkg.longTermMemories) pkg.tokenEstimate += XMTokenEstimate(m.content) + 4;
    for (JGPTMemoryItem *m in pkg.longTermInferences) pkg.tokenEstimate += XMTokenEstimate(m.content) + 4;

    JGPTLog(@"[上下文构建] 任务=%ld 会话=%@ 窗口=%ld 原始条数=%lu 已去重=%d 估算Token≈%ld 预算=%ld",
             (long)task, chatID, (long)windowLines, (unsigned long)raw.count,
             pkg.currentMessageWasDeduplicated, (long)pkg.tokenEstimate, (long)tokenBudget);

    return pkg;
}

@end
