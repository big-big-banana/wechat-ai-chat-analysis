#import "JGPTContextBuilder.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTTimeSemantics.h"

// 不直接依赖 JGPTCommon（它引 UIKit）；自取两个小 helper，保证本文件可纯 Foundation 编译/测试
// （与 JGPTSearchIndex.m 同一套路）。JGPTString/JGPTLog 在此文件内用本地别名等价实现。
static NSString *XMStr(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }
#ifdef JGPT_BUILD_MODEL_QUERY
#import "JGPTCommon.h"
#define XMLog(fmt, ...) JGPTLog(fmt, ##__VA_ARGS__)
#else
#define XMLog(fmt, ...) do {} while (0)
#endif

// 粗略估算：中文约 1 字 ≈ 1.5 token，英文 4 字母 ≈ 1 token。
// 这里只做预算裁剪的粗判断，不做精确 tokenizer（本阶段不引入新依赖）。
static NSInteger XMTokenEstimate(NSString *s) {
    if (!s.length) return 0;
    return (NSInteger)(s.length * 1.5);
}

// P4.4：集中封装的 Token 估算（= XMTokenEstimate）。
// 局限（注释留痕，避免被当成精确值）：
//   - 这是字符数 ×1.5 的粗估算，对中文偏保守、对纯英文偏多、对 emoji/数字/标点不区分；
//   - 不等于任何模型的真实 token 数；仅用于预算裁剪的相对优先级判断；
//   - 以后要接真实 tokenizer，只需替换 XMTokenEstimate 一处（所有预算逻辑都走它）。
static NSInteger XMContextTokenEstimate(NSString *s) { return XMTokenEstimate(s); }

// P4.4：判定「有效词」：非空且不是纯空白/标点（中文标点 + 英文标点 + 空格/换行）。
static NSCharacterSet *XMPunctuationSet(void) {
    static NSCharacterSet *cs = nil;
    static dispatch_once_t t;
    dispatch_once(&t, ^{
        // 用字面量集，避免依赖 SDK 较新的 NSCharacterSet 便捷 API；
        // 覆盖中英常见标点 + 空白 + 引号括号。
        NSString *chars = @" \t\n\r.!?;:,.。！？；：、…~“”‘’\"'()（）[]【】<>";
        cs = [NSCharacterSet characterSetWithCharactersInString:chars];
    });
    return cs;
}

// 去掉首尾空白/标点后的有效内容；空/纯标点返回空串。
static NSString *XMTrimMeaningful(NSString *s) {
    NSString *v = XMStr(s);
    if (!v.length) return @"";
    NSRange r = [v rangeOfCharacterFromSet:XMPunctuationSet()];
    if (r.location == NSNotFound) return @""; // 全是标点/空白
    return [v stringByTrimmingCharactersInSet:XMPunctuationSet()];
}

// P4.4：把「原始 queryText + 查询理解结果」构造成一个用于检索的关键词串。
// 规则（对应任务红线）：
//   1) 优先用有效 topic（非空、非纯标点）作为检索主题；topic 无效则回退原始 queryText（不丢用户原意）。
//   2) 把去重后的有效 entities 追加进关键词（去空白/去空串/去重/去与主题重复的）。
//   3) references / constraints / ambiguity 一律【不】当普通关键词（它们是记录性结构，
//      指代未消解、否定语义，直接当关键词会引入误命中）——本方法完全不读它们。
//   4) 理解结果为 nil / 全空时，正常回退到原始 queryText（不伪造理解结果）。
// 返回可空（queryText 空且 topic 空时返回空串，调用方据此判断是否跳过检索）。
static NSString *XMBuildSearchQuery(NSString *queryText, JGPTQueryUnderstanding *u) {
    // 验收修正（P4.4 定向审查问题 1）：原始 queryText 必须保留，topic/entities 只【增强】检索、
    // 不得无条件取代原始问题。做法：以「原始 queryText 的有效词」为基底，
    // 再把有效 topic / entities 作为【补充关键词】追加（去重/去空/去纯标点），保证用户原意不丢。
    // references/constraints/ambiguity 仍完全不参与（记录性结构）。
    NSMutableArray<NSString *> *terms = [NSMutableArray array];
    NSMutableSet<NSString *> *used = [NSMutableSet set];
    // 1) 原始 queryText 的有效内容打底（保留用户原意；空/纯标点则打底为空）
    NSString *base = XMTrimMeaningful(queryText ?: @"");
    if (base.length) { [terms addObject:base]; [used addObject:base]; }
    // 2) topic：有效则作为补充关键词追加（不与基底/彼此重复）
    NSString *topic = u ? XMTrimMeaningful(u.topic) : @"";
    if (topic.length && ![used containsObject:topic]) { [terms addObject:topic]; [used addObject:topic]; }
    // 3) entities：逐条去空白/空串/纯标点/重复后追加
    if (u && u.entities.count) {
        for (NSString *e in u.entities) {
            NSString *et = XMTrimMeaningful(e);
            if (et.length == 0) continue;             // 空 / 纯标点 → 不加
            if ([used containsObject:et]) continue;  // 重复 / 与已有词相同 → 不加
            [used addObject:et];
            [terms addObject:et];
        }
    }
    return [terms componentsJoinedByString:@" "]; // 全部为空时返回 @""（调用方据此跳过检索）
}

// P4.4：预算裁剪。budget<=0 时原样返回（旧行为）。budget>0 时按「保留优先级」裁剪 pkg：
//   优先级（高→低）：① 高相关检索结果  ② 相关长期记忆  ③ 必要近期对话  ④ 低相关近期消息  ⑤ 其余。
// 实现约束（对应红线）：
//   - 只改 pkg 的副本视图（history 文本 / searchedResults / longTermMemories），不改任何原始 DB 对象；
//   - 同一会话消息保持时间顺序；不跨会话；不截断单条字符串凑数（按整条消息为单位丢）；
//   - 保留 high-relevance 检索结果 + 相关长期记忆优先；低相关 / 低置信内容先丢；
//   - 裁剪后重算 tokenEstimate 反映实际保留内容；预算仍不够 → pkg.budgetShortfall=YES（不伪造、不静默丢必要内容）。
// 返回重算后的实际估算 token 数。
static NSInteger XMApplyTokenBudget(JGPTContextPackage *pkg, NSInteger budget) {
    if (budget <= 0 || !pkg) return pkg ? pkg.tokenEstimate : 0; // 旧行为：不裁剪

    // 单一 shared 预算：从高优先级往低优先级贪心塞，塞不下就停（后面的更低价值）。
    // 注意：currentMessage + memoryNote 摘要 是不可丢的「最小必要上下文」，先占预算余量；
    // 若连它们都装不下，仍保留它们（最小必要），但标 budgetShortfall。
    NSInteger reserve = XMContextTokenEstimate(pkg.currentMessage)
                       + XMContextTokenEstimate([pkg.memoryNote brief] ?: @"");
    NSInteger remaining = budget - reserve; // 分给「检索 + 长期记忆 + 窗口」的预算
    if (remaining < 0) remaining = 0;

    // 1) 检索结果：按相关性降序（JGPTSearchIndex.search: 已排好，这里再兜底一次），高相关先塞。
    if (pkg.searchedResults.count) {
        NSArray<JGPTSearchResult *> *sorted = [pkg.searchedResults sortedArrayUsingComparator:^NSComparisonResult(JGPTSearchResult *a, JGPTSearchResult *b) {
            if (a.relevance != b.relevance) return a.relevance > b.relevance ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSMutableArray *kept = [NSMutableArray array];
        for (JGPTSearchResult *r in sorted) {
            NSInteger cost = XMContextTokenEstimate(r.content ?: @"") + 8;
            if ((NSInteger)kept.count == 0 || cost <= remaining) { [kept addObject:r]; remaining -= cost; }
            else break; // 低相关的不塞了
        }
        pkg.searchedResults = [kept copy];
    }

    // 2) 长期记忆：按置信度降序（相关=高置信先留），低置信先丢。
    if (pkg.longTermMemories.count) {
        NSArray<JGPTMemoryItem *> *sorted = [pkg.longTermMemories sortedArrayUsingComparator:^NSComparisonResult(JGPTMemoryItem *a, JGPTMemoryItem *b) {
            if (a.confidence != b.confidence) return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSMutableArray *kept = [NSMutableArray array];
        for (JGPTMemoryItem *m in sorted) {
            NSInteger cost = XMContextTokenEstimate(m.content ?: @"") + 4;
            if ((NSInteger)kept.count == 0 || cost <= remaining) { [kept addObject:m]; remaining -= cost; }
            else break; // 低置信的不塞了
        }
        pkg.longTermMemories = [kept copy];
    }

    // 2b) 推断类长期记忆（longTermInferences）：JGPTPrompts 会把它拼进 Prompt，
    //     必须同样纳入预算（按置信度降序保留），否则 tokenEstimate 与最终 Prompt 不一致。
    if (pkg.longTermInferences.count) {
        NSArray<JGPTMemoryItem *> *sorted = [pkg.longTermInferences sortedArrayUsingComparator:^NSComparisonResult(JGPTMemoryItem *a, JGPTMemoryItem *b) {
            if (a.confidence != b.confidence) return a.confidence > b.confidence ? NSOrderedAscending : NSOrderedDescending;
            return NSOrderedSame;
        }];
        NSMutableArray *kept = [NSMutableArray array];
        for (JGPTMemoryItem *m in sorted) {
            NSInteger cost = XMContextTokenEstimate(m.content ?: @"") + 4;
            if ((NSInteger)kept.count == 0 || cost <= remaining) { [kept addObject:m]; remaining -= cost; }
            else break;
        }
        pkg.longTermInferences = [kept copy];
    }

    // 3) 窗口 history：按行保留（最新优先，从末尾往开头塞），最旧/低相关的先丢，保持会话内时间顺序。
    if (pkg.history.length) {
        NSArray *lines = [pkg.history componentsSeparatedByString:@"\n"];
        NSMutableArray *kept = [NSMutableArray array];
        for (NSInteger i = (NSInteger)lines.count - 1; i >= 0; i--) {
            NSString *line = lines[i];
            if (!line.length) continue;
            NSInteger cost = XMContextTokenEstimate(line) + 4;
            if ((NSInteger)kept.count == 0 || cost <= remaining) { [kept insertObject:line atIndex:0]; remaining -= cost; }
            else break; // 最旧的丢
        }
        pkg.history = kept.count ? [kept componentsJoinedByString:@"\n"] : @"";
    }

    // 4) 重算 tokenEstimate 反映「实际保留」的内容（含最小必要的 currentMessage + note 摘要）
    pkg.tokenEstimate = XMContextTokenEstimate(pkg.history)
                      + XMContextTokenEstimate(pkg.currentMessage)
                      + XMContextTokenEstimate([pkg.memoryNote brief] ?: @"");
    for (JGPTSearchResult *r in pkg.searchedResults) pkg.tokenEstimate += XMContextTokenEstimate(r.content ?: @"") + 8;
    for (JGPTMemoryItem *m in pkg.longTermMemories) pkg.tokenEstimate += XMContextTokenEstimate(m.content ?: @"") + 4;
    // longTermInferences 也进 Prompt（见 JGPTPrompts），必须计入估算
    for (JGPTMemoryItem *m in pkg.longTermInferences) pkg.tokenEstimate += XMContextTokenEstimate(m.content ?: @"") + 4;

    // 5) 预算仍不够 → 标记不足（不伪造、不静默丢必要内容；最小必要的 currentMessage/note 始终保留）
    pkg.budgetShortfall = (pkg.tokenEstimate > budget);
    return pkg.tokenEstimate;
}

// P4.4：按「最终上下文实际由哪些来源组成」(语义 A) 统一决定 contextSource。
//   - 有检索结果 + 有窗口 → Hybrid；
//   - 只有检索结果（无窗口）→ QueryDriven；
//   - 无检索结果（纯窗口 / 检索没跑成）→ RecentWindow。
// 与 budgetShortfall 正交：shortfall 是「降级标记」(B 关切)，不改变 composition 判定；
// 即使 shortfall 把窗口裁光，最终构成仍是「只有检索结果」→ QueryDriven（如实描述构成），
// 降级/不足事实由 pkg.budgetShortfall 单独承载，不混进 contextSource。
static JGPTContextSource XMXContextSourceFor(JGPTContextPackage *pkg) {
    if (pkg.searchedResults.count > 0) {
        return (pkg.history.length > 0) ? JGPTContextSourceHybrid : JGPTContextSourceQueryDriven;
    }
    return JGPTContextSourceRecentWindow;
}

// 历史里最近一条如果和「当前消息」完全一致（含角色），说明历史已经含了当前消息，
// 需要剔除，避免 Prompt 里同一句话出现两次。
static NSArray<NSDictionary *> *XMDedupeTrailingCurrentMessage(NSArray<NSDictionary *> *history, NSString *currentMessage) {
    if (!currentMessage.length || !history.count) return history;
    NSDictionary *last = history.lastObject;
    if (![last isKindOfClass:[NSDictionary class]]) return history;
    NSString *content = XMStr(last[@"content"]);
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
        NSString *role = XMStr(m[@"role"]);
        if ([role isEqualToString:@"assistant"]) continue;
        [out addObject:m];
    }
    return out;
}

static NSString *XMFormatHistoryLines(NSArray<NSDictionary *> *lines) {
    if (!lines.count) return @"";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *m in lines) {
        NSString *role = [XMStr(m[@"role"]) isEqualToString:@"assistant"] ? @"我" : @"对方";
        NSString *text = XMStr(m[@"content"]);
        NSString *sender=XMStr(m[@"senderID"]);
        if ([m[@"directionVerified"] isEqual:@YES] && sender.length) role=[NSString stringWithFormat:@"%@（发送者ID:%@）",[role isEqual:@"我"] ? @"我" : @"其他发言人",sender];
        // 图片消息：如果历史条目里有 imageRef，把存档后的 AI 描述拼到该行后面，
        // 让分析模块知道"这里有一张图，图里是 xxx"
        NSString *imageRef = XMStr(m[@"imageRef"]);
        NSString *imageDesc = XMStr(m[@"imageDesc"]);
        if (imageRef.length) {
            NSString *desc = imageDesc.length ? imageDesc : @"（已在本地存档）";
            text = [NSString stringWithFormat:@"%@ [图片：%@]", text, desc];
        }
        if (text.length) [out addObject:[NSString stringWithFormat:@"%@：%@", role, text]];
    }
    return [out componentsJoinedByString:@"\n"];
}

static NSArray<NSDictionary *> *XMHistoryBeforeMessage(JGPTMemoryStore *store, NSString *chat, NSString *key, NSTimeInterval cutoff) {
    NSArray *history = [store historyFor:chat];
    NSMutableArray *eligible = [NSMutableArray array];
    BOOL pastAnchor = NO;
    for (NSDictionary *entry in history) {
        if (key.length && [key isEqual:entry[@"messageKey"]]) { pastAnchor = YES; continue; }
        NSTimeInterval timestamp = [entry[@"timestamp"] doubleValue];
        if (cutoff > 0) {
            if (timestamp <= 0 || timestamp > cutoff || (pastAnchor && timestamp == cutoff)) continue;
        } else if (pastAnchor) break;
        [eligible addObject:entry];
    }
    if (cutoff <= 0) return eligible;
    return [eligible sortedArrayWithOptions:NSSortStable usingComparator:^NSComparisonResult(NSDictionary *a, NSDictionary *b) {
        return [a[@"timestamp"] compare:b[@"timestamp"]];
    }];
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
    NSArray *raw = [[JGPTMemoryStore shared] recentHistoryFor:chatID limit:windowLines];
    return [self packageForTask:task currentMessage:currentMessage chatID:chatID windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:mode includeOwnReplies:includeOwnReplies rawHistory:raw anchored:NO cutoff:0];
}

+ (JGPTContextPackage *)packageForTask:(JGPTContextTaskType)task currentMessage:(NSString *)currentMessage chatID:(NSString *)chatID windowLines:(NSInteger)windowLines tokenBudget:(NSInteger)tokenBudget longTermMemoryMode:(JGPTLongTermMemoryMode)mode includeOwnReplies:(BOOL)includeOwnReplies rawHistory:(NSArray<NSDictionary *> *)raw anchored:(BOOL)anchored cutoff:(NSTimeInterval)cutoff {
    JGPTContextPackage *pkg = [[JGPTContextPackage alloc] init];
    pkg.chatID = chatID;
    pkg.currentMessage = currentMessage;
    pkg.taskType = task;
    pkg.budgetTokens = tokenBudget;

    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    pkg.rawHistoryCount = (NSInteger)raw.count;

    NSArray<NSDictionary *> *deduped = anchored ? raw : XMDedupeTrailingCurrentMessage(raw, currentMessage);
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
                NSInteger cost = XMTokenEstimate(XMStr(m[@"content"])) + 4; // 角色前缀开销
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
    if (cutoff > 0 && pkg.memoryNote.updatedAt > cutoff) pkg.memoryNote = nil;

    // 长期记忆按任务类型分层，避免"所有记忆无差别塞进每一次 Prompt"：
    // 默认用调用方传进来的 mode（Judge/Draft 通常是 Compact，Full 分析任务用 Full）；
    // 但 Memory 任务本身就是在"更新"记忆，无论请求哪种模式都强制 None，不能拿旧记忆喂自己
    pkg.longTermMemoryMode = (task == JGPTContextTaskMemory) ? JGPTLongTermMemoryModeNone : mode;

    if (pkg.longTermMemoryMode != JGPTLongTermMemoryModeNone) {
        NSArray<JGPTMemoryItem *> *active = [store activeItemsForChatID:chatID];
        if (cutoff > 0) active = [active filteredArrayUsingPredicate:[NSPredicate predicateWithBlock:^BOOL(JGPTMemoryItem *item, NSDictionary *bindings) { return item.createdAt <= cutoff && item.updatedAt <= cutoff; }]];
        NSMutableArray *facts = [NSMutableArray array];
        NSMutableArray *inferences = [NSMutableArray array];
        for (JGPTMemoryItem *m in active) {
            if (![store hasCompleteSourcesForItem:m]) continue;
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

    XMLog(@"[上下文构建] 任务=%ld 会话=%@ 窗口=%ld 原始条数=%lu 已去重=%d 估算Token≈%ld 预算=%ld",
             (long)task, chatID, (long)windowLines, (unsigned long)raw.count,
             pkg.currentMessageWasDeduplicated, (long)pkg.tokenEstimate, (long)tokenBudget);

    return pkg;
}

// ================= P4.3 查询驱动统一上下文 =================

// 便捷封装：自建 P3 对象后走完整版。
// 红线（P4.5 补充修正）：referenceTime 透传给 P3 查询理解；调用方保证它是「可信的原始消息发送时间」
// 或 0（unknown）。0 不在此兜底当前时间——交 JGPTRelativeTime resolve:referenceTime:0 生成 [JGPTTimeRef unknown]，
// 不触发错误的相对时间推断；需要「相对现在」的调用方应显式传当前时刻，而不是传 0。
+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              windowLines:(NSInteger)windowLines
                               tokenBudget:(NSInteger)tokenBudget {
    NSTimeInterval ref = referenceTime; // 透传：0=unknown（P3 会生成 unknown 时间引用），不用当前时间冒充
    JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:queryText
                                                                 referenceTime:ref
                                                                      timezone:@"Asia/Shanghai"];
    JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:chatID];
    return [self packageForQuery:queryText chatID:chatID referenceTime:ref
                 queryUnderstanding:u searchIndex:idx windowLines:windowLines tokenBudget:tokenBudget];
}

// P4.3 完整版：查询驱动的统一上下文构建。
// 原则（对应审计红线）：
//  - 任何单项失败（查询空 / 理解失败 / 检索为空 / 索引不可用）都不破坏「最近窗口」基线；
//  - 相对时间必须用显式 referenceTime，解析不出就 unknown，绝不伪造；
//  - Hybrid 去重用稳定 messageKey（JGPTSearchResult.sourceIds / 历史 entry 的 messageKey），
//    绝不凭「文本相同」合并；不改变原始历史顺序，不破坏时间/发送者信息。
+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              queryUnderstanding:(JGPTQueryUnderstanding *)queryUnderstanding
                                   searchIndex:(id)searchIndex
                               windowLines:(NSInteger)windowLines
                                tokenBudget:(NSInteger)tokenBudget {
    // 默认 Compact（手动/自动分析的既有策略）；换一批等需要 Full 的入口用下面带 mode 的版本。
    return [self packageForQuery:queryText chatID:chatID referenceTime:referenceTime
                 queryUnderstanding:queryUnderstanding searchIndex:searchIndex
                        windowLines:windowLines tokenBudget:tokenBudget
                 longTermMemoryMode:JGPTLongTermMemoryModeCompact];
}

// P4.5 补充修正：带长期记忆模式的查询驱动入口（regenerate 用 Full）。
+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText
                                 chatID:(NSString *)chatID
                        referenceTime:(NSTimeInterval)referenceTime
                              queryUnderstanding:(JGPTQueryUnderstanding *)queryUnderstanding
                                   searchIndex:(id)searchIndex
                               windowLines:(NSInteger)windowLines
                                tokenBudget:(NSInteger)tokenBudget
                         longTermMemoryMode:(JGPTLongTermMemoryMode)longTermMemoryMode {
    return [self packageForQuery:queryText chatID:chatID referenceTime:referenceTime queryUnderstanding:queryUnderstanding searchIndex:searchIndex windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:longTermMemoryMode anchorMessageKey:nil anchored:NO];
}

+ (JGPTContextPackage *)packageForAnalysis:(NSString *)text chatID:(NSString *)chatID messageKey:(NSString *)key referenceTime:(NSTimeInterval)referenceTime windowLines:(NSInteger)windowLines tokenBudget:(NSInteger)tokenBudget longTermMemoryMode:(JGPTLongTermMemoryMode)mode {
    JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:text referenceTime:referenceTime timezone:@"Asia/Shanghai"];
    JGPTSearchIndex *index = [[JGPTSearchIndex alloc] initWithChatID:chatID];
    return [self packageForQuery:text chatID:chatID referenceTime:referenceTime queryUnderstanding:u searchIndex:index windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:mode anchorMessageKey:key anchored:YES];
}

+ (JGPTContextPackage *)packageForQuery:(NSString *)queryText chatID:(NSString *)chatID referenceTime:(NSTimeInterval)referenceTime queryUnderstanding:(JGPTQueryUnderstanding *)queryUnderstanding searchIndex:(id)searchIndex windowLines:(NSInteger)windowLines tokenBudget:(NSInteger)tokenBudget longTermMemoryMode:(JGPTLongTermMemoryMode)longTermMemoryMode anchorMessageKey:(NSString *)key anchored:(BOOL)anchored {
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSArray *eligible = anchored ? XMHistoryBeforeMessage(store, chatID, key, referenceTime) : nil;
    BOOL includeOwn = anchored && [JGPTConfig shared].includeOwnRepliesInContext;
    NSArray *window = anchored ? XMFilterOutAssistantMessagesIfNeeded(eligible, includeOwn) : [store recentHistoryFor:chatID limit:windowLines];
    if (anchored && windowLines > 0 && window.count > (NSUInteger)windowLines) window = [window subarrayWithRange:NSMakeRange(window.count - windowLines, windowLines)];
    JGPTContextPackage *pkg = [self packageForTask:JGPTContextTaskJudge currentMessage:queryText chatID:chatID windowLines:windowLines tokenBudget:tokenBudget longTermMemoryMode:longTermMemoryMode includeOwnReplies:includeOwn rawHistory:window anchored:anchored cutoff:anchored ? referenceTime : 0];

    pkg.budgetTokens = tokenBudget;

    // 2) 查询理解结果写入 package（可空；失败/空查询时留 nil，不伪造）。
    //    这里只做「存结果」；查询构造（topic/entities）与 Prompt 格式化都在检索调用处/P4.4 消费。
    pkg.queryUnderstanding = queryUnderstanding;

    // 3) 检索 + Hybrid 合并。只有拿到索引且查询非空时才走检索路径。
    JGPTSearchIndex *idx = [searchIndex isKindOfClass:[JGPTSearchIndex class]] ? (JGPTSearchIndex *)searchIndex : nil;
    BOOL queryEmpty = (queryText.length == 0);
    BOOL indexed = (idx != nil);

    if (!queryEmpty && indexed) {
        // 用理解层解析出的时间范围（相对时间基准 = 显式 referenceTime；解析不出 = unknown，不伪造）
        JGPTTimeRef *tr = (queryUnderstanding && queryUnderstanding.timeRange.anchor > 0)
            ? queryUnderstanding.timeRange : [JGPTTimeRef unknown];
        // P4.4：查询构造 = 有效 topic + 去重 entities，回退原始 queryText（不丢用户原意）；
        // references/constraints/ambiguity 不当关键词（记录性结构，见 XMBuildSearchQuery 注释）。
        NSString *searchQuery = XMBuildSearchQuery(queryText, queryUnderstanding);
        NSArray<JGPTSearchResult *> *hits = [idx search:searchQuery
                                               backends:(JGPTSearchBackendKeyword | JGPTSearchBackendTime | JGPTSearchBackendMemory)
                                                limit:50
                                            timeRange:tr];

        // Hybrid 去重：收集「最近窗口里已有的稳定标识」，检索结果若与窗口同一 messageKey 则丢弃
        //（避免同一条消息在 history 与 searchedResults 里各出现一次）。
        NSMutableSet<NSString *> *windowKeys = [NSMutableSet set];
        for (NSDictionary *e in window) {
            NSString *mk = XMStr(e[@"messageKey"]);
            if (mk.length) [windowKeys addObject:mk];
        }

        NSMutableArray<JGPTSearchResult *> *kept = [NSMutableArray array];
        NSMutableSet<NSString *> *seen = [NSMutableSet set]; // 检索结果内部的稳定标识去重
        NSMutableSet *eligibleKeys = [NSMutableSet set];
        if (anchored) for (NSDictionary *entry in XMFilterOutAssistantMessagesIfNeeded(eligible, includeOwn)) {
            NSString *eligibleKey = XMStr(entry[@"messageKey"]);
            if (eligibleKey.length) [eligibleKeys addObject:eligibleKey];
        }
        NSMutableSet *eligibleMemoryIDs = [NSMutableSet set];
        if (anchored && referenceTime > 0) for (JGPTMemoryItem *item in [store activeItemsForChatID:chatID]) {
            if (item.memoryId.length && item.createdAt <= referenceTime && item.updatedAt <= referenceTime) [eligibleMemoryIDs addObject:item.memoryId];
        }
        for (JGPTSearchResult *r in hits) {
            if (!r) continue;
            // P4.3.2 定向修复：按 kind 分选去重键，message 与 memory 是不同数据层，绝不互相去重。
            BOOL isMemory = [r.kind isEqualToString:@"memory"];
            if (r.isStale || !r.sourceVerified) continue;
            NSString *stableKey = isMemory ? r.memoryId : (r.sourceIds.firstObject ?: @"");

            if (anchored && !isMemory && ![eligibleKeys containsObject:stableKey]) continue;
            if (anchored && isMemory && referenceTime > 0 && (!r.memoryId.length || ![eligibleMemoryIDs containsObject:r.memoryId])) continue;
            if (isMemory) {
                // 双通道去重：若该 memoryId 已在结构化长期记忆通道（事实 longTermMemories 或
                // 推断 longTermInferences，Full 模式两者都有）里，就不进 searchedResults
                // （避免同一条记忆未来被注入两次）。不删长期记忆通道里的对象。
                BOOL inLongTerm = NO;
                for (JGPTMemoryItem *lm in pkg.longTermMemories) {
                    if (lm.memoryId.length && [lm.memoryId isEqualToString:r.memoryId]) { inLongTerm = YES; break; }
                }
                if (!inLongTerm) {
                    for (JGPTMemoryItem *li in pkg.longTermInferences) {
                        if (li.memoryId.length && [li.memoryId isEqualToString:r.memoryId]) { inLongTerm = YES; break; }
                    }
                }
                if (inLongTerm) continue;
                // memory-kind 不用 sourceIds.firstObject 冒充身份，也不用窗口 messageKey 过滤。
                // memoryId 为空：保留结果（不丢），记诊断日志（不伪造身份）。
                if (r.memoryId.length) {
                    if ([seen containsObject:r.memoryId]) continue; // 检索结果内部重复 memoryId → 丢
                    [seen addObject:r.memoryId];
                } else {
                    XMLog(@"[P4.3 去重] memory-kind 结果缺 memoryId（kind=%@ content=%@），保留且不去重",
                         r.kind, [r.content substringToIndex:MIN((NSUInteger)20, r.content.length)]);
                }
            } else {
                // message-kind：用 messageKey（sourceIds.firstObject）；与窗口同 key → 丢；内部重复 → 丢。
                if (stableKey.length) {
                    if ([windowKeys containsObject:stableKey]) continue;
                    if ([seen containsObject:stableKey]) continue;
                    [seen addObject:stableKey];
                }
                // message-kind 无 key：保留（无身份，不靠文本去重）
            }
            [kept addObject:r];
        }
        pkg.searchedResults = [kept copy];
        // P4.4 contextSource 语义 = A「最终上下文实际由哪些来源组成」（与组装策略 B 解耦）：
        //   - 检索结果非空 且 窗口也在 → Hybrid（窗口 + 检索共同构成）。
        //   - 只有检索结果（无窗口）→ QueryDriven。
        //   - 检索结果空 → RecentWindow（纯窗口 / 没跑成有效检索）。
        // 这里先按「检索完、预算裁前」的构成定一次；预算裁剪若改动构成，末尾会再统一重定（见下）。
        pkg.contextSource = XMXContextSourceFor(pkg);
    } else if (queryEmpty) {
        // 查询为空：不做检索，纯最近窗口。
        pkg.searchedResults = @[];
        pkg.contextSource = JGPTContextSourceRecentWindow;
    } else {
        // 有查询但索引不可用：安全降级到最近窗口，保留理解结果（供 P4.4 判断）。
        pkg.searchedResults = @[];
        pkg.contextSource = JGPTContextSourceRecentWindow;
        XMLog(@"[P4.3 查询驱动] 会话=%@ 有查询但检索索引不可用，降级为最近窗口", chatID);
    }

    // 4) P4.4：Token 预算裁剪。budget<=0 保持旧行为；budget>0 按保留优先级裁剪并记录 budgetShortfall。
    //    裁剪在组装完之后、统一作用于「当前 pkg」，不修改原始 DB / 记忆 / 消息对象。
    if (tokenBudget > 0) {
        XMApplyTokenBudget(pkg, tokenBudget);
        // 预算裁剪可能改变最终构成（如把窗口裁光）→ 按「实际保留的上下文」统一重定 contextSource。
        // contextSource = 语义 A（实际构成）；降级/不足事实由 budgetShortfall 单独承载，二者不混淆。
        pkg.contextSource = XMXContextSourceFor(pkg);
    }

    XMLog(@"[P4.3 查询驱动] 会话=%@ 查询=%@ 来源=%ld 检索结果=%lu 预算=%ld 估算=%ld 不足=%d",
             chatID, queryText ?: @"(空)", (long)pkg.contextSource, (unsigned long)pkg.searchedResults.count,
             (long)tokenBudget, (long)pkg.tokenEstimate, (int)pkg.budgetShortfall);
    return pkg;
}

@end
