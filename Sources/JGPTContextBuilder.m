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

    // Token 预算：只在给了预算时做二次裁剪（按最新优先，从老往新截掉超预算的部分）
    if (tokenBudget > 0 && deduped.count > 1) {
        NSMutableArray *kept = [NSMutableArray array];
        NSInteger used = 0;
        NSInteger reserve = XMTokenEstimate(currentMessage) + 400; // 当前消息 + note 摘要的余量
        for (NSInteger i = (NSInteger)deduped.count - 1; i >= 0; i--) {
            NSDictionary *m = deduped[i];
            NSInteger cost = XMTokenEstimate(JGPTString(m[@"content"])) + 4; // 角色前缀开销
            if (used + cost > tokenBudget - reserve) break;
            [kept insertObject:m atIndex:0];
            used += cost;
        }
        if (kept.count) deduped = kept;
    }

    pkg.history = XMFormatHistoryLines(deduped);
    pkg.memoryNote = [store noteFor:chatID];

    pkg.tokenEstimate = XMTokenEstimate(pkg.history)
                      + XMTokenEstimate(pkg.currentMessage)
                      + XMTokenEstimate([pkg.memoryNote brief] ?: @"");

    JGPTLog(@"[ContextBuilder] task=%ld chat=%@ window=%ld raw=%lu dedup=%d historyTokens≈%ld budget=%ld",
             (long)task, chatID, (long)windowLines, (unsigned long)raw.count,
             pkg.currentMessageWasDeduplicated, (long)pkg.tokenEstimate, (long)tokenBudget);

    return pkg;
}

@end
