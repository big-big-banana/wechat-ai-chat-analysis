#import "JGPTSearchIndex.h"
#import "JGPTMemoryStore.h"
// 不直接依赖 JGPTCommon（它引 UIKit）；自取两个小 helper，保证本文件可纯 Foundation 编译/测试
static NSString *XStr(id v) { return [v isKindOfClass:[NSString class]] ? v : nil; }
static double XDbl(id v) { return [v respondsToSelector:@selector(doubleValue)] ? [v doubleValue] : 0; }

static NSInteger XMTokEst(NSString *s) { return s.length ? (NSInteger)(s.length * 1.5) : 0; }

@implementation JGPTSearchResult
- (NSDictionary *)dictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"kind"] = self.kind ?: @"";
    d[@"chatID"] = self.chatID ?: @"";
    d[@"content"] = self.content ?: @"";
    d[@"sourceIds"] = self.sourceIds ?: @[];
    d[@"relevance"] = @((double)self.relevance);
    d[@"confidence"] = @((double)self.confidence);
    d[@"memoryType"] = @((NSInteger)self.memoryType);
    if (self.memoryId.length) d[@"memoryId"] = self.memoryId; // P4.3.2：仅 memory-kind 有值，保持旧字段兼容
    d[@"sourceVerified"] = @(self.sourceVerified);
    d[@"isStale"] = @(self.isStale);
    if (self.disambiguation.length) d[@"disambiguation"] = self.disambiguation;
    if (self.time.anchor > 0) d[@"time"] = [self.time dictionary];
    return d;
}
@end

@implementation JGPTContextCandidate
- (NSDictionary *)dictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"tokenEstimate"] = @((NSInteger)self.tokenEstimate);
    d[@"why"] = self.why ?: @"";
    d[@"result"] = [self.result dictionary] ?: @{};
    return d;
}
@end

@implementation JGPTSearchIndex

- (instancetype)initWithChatID:(NSString *)chatID {
    if (self = [super init]) { _chatID = [chatID copy]; }
    return self;
}

- (JGPTMemoryStore *)store { return [JGPTMemoryStore shared]; }

// 关键词命中数：query 分词后在 content 里命中的个数（朴素：按空格/标点切 + 整词包含）
static NSInteger XMKeywordHits(NSString *content, NSString *query) {
    if (!content.length || !query.length) return 0;
    // 简单分词：按中文逐字 + 英文单词。这里保守用“query 里每个 2 字子串命中数”太噪，
    // 改为：把 query 拆成 2~4 字滑窗词，统计在 content 里出现的去重词数。
    NSCharacterSet *sep = [NSCharacterSet characterSetWithCharactersInString:@" ,.!?;:“”‘’()[]{}，。！？；：、"];
    NSArray *qParts = [query componentsSeparatedByCharactersInSet:sep];
    NSMutableSet *qTokens = [NSMutableSet set];
    for (NSString *p in qParts) {
        NSString *t = [p stringByTrimmingCharactersInSet:[NSCharacterSet whitespaceAndNewlineCharacterSet]];
        if (t.length >= 2) [qTokens addObject:t];
        // 中文 2 字滑窗（补充没被标点切开的词）
        if (t.length >= 4) {
            for (NSUInteger i = 0; i + 2 <= t.length; i++) [qTokens addObject:[t substringWithRange:NSMakeRange(i, 2)]];
        }
    }
    NSInteger hits = 0;
    for (NSString *tok in qTokens) if ([content containsString:tok]) hits++;
    return hits;
}

- (NSArray<JGPTSearchResult *> *)search:(NSString *)query
                               backends:(JGPTSearchBackend)backends
                                limit:(NSInteger)limit
                             timeRange:(JGPTTimeRef *)timeRange {
    JGPTMemoryStore *store = [self store];
    NSMutableArray<JGPTSearchResult *> *out = [NSMutableArray array];

    // ---- 1) 关键词 + 时间：扫原始历史 ----
    if (backends & (JGPTSearchBackendKeyword | JGPTSearchBackendTime)) {
        NSArray *hist = [store historyFor:self.chatID];
        for (NSDictionary *e in hist) {
            NSString *content = XStr(e[@"content"]);
            if (!content.length) continue;
            double ts = XDbl(e[@"timestamp"]);
            JGPTTimeRef *t = [JGPTTimeSemantics timeRefForEntry:e];
            // 时间过滤
            if ((backends & JGPTSearchBackendTime) && timeRange.anchor > 0 && timeRange.precision != JGPTTimePrecisionUnknown) {
                // 粗粒度：把 timeRange 放大到它所属“天”区间 ± 容差再比（不精确到秒误杀）
                if (ts > 0) {
                    double lo = timeRange.anchor - 86400 * 2; // 宽松下界
                    double hi = timeRange.anchor + 86400 * 2; // 宽松上界
                    if (ts < lo || ts > hi) continue;
                }
            }
            JGPTSearchResult *r = [JGPTSearchResult new];
            r.kind = @"message"; r.chatID = self.chatID; r.content = content;
            r.sourceIds = e[@"messageKey"] ? @[(NSString *)e[@"messageKey"]] : @[];
            r.time = t; r.confidence = 1.0; // 原文=事实源
            r.sourceVerified = YES;          // 原文本就在库里
            if (backends & JGPTSearchBackendKeyword) {
                r.relevance = MIN(1.0, (double)XMKeywordHits(content, query) * 0.2);
            } else {
                r.relevance = 0.5; // 纯时间命中给个中位分
            }
            if (ts == 0) { r.disambiguation = @"该消息无时间戳（时间未知），按序号排序"; }
            [out addObject:r];
        }
    }

    // ---- 2) 记忆检索（带 type/status/confidence/时间有效性）+ 原文回溯 ----
    if (backends & JGPTSearchBackendMemory) {
        NSArray<JGPTMemoryItem *> *items = [store activeItemsForChatID:self.chatID];
        for (JGPTMemoryItem *m in items) {
            JGPTSearchResult *r = [JGPTSearchResult new];
            r.kind = @"memory"; r.chatID = self.chatID; r.content = m.content;
            r.sourceIds = m.sourceMessageIds ?: @[];
            r.memoryType = m.type;
            r.memoryId = m.memoryId; // P4.3.2：memory-kind 稳定身份（来自 JGPTMemoryItem.memoryId）
            r.confidence = m.confidence;
            // 时间：优先 occurredAt（=eventTimeStart），缺失则 unknown
            r.time = (m.occurredAt > 0)
                ? ({ JGPTTimeRef *rr=[JGPTTimeRef new]; rr.anchor=m.occurredAt; rr.precision=JGPTTimePrecisionDay; rr.source=JGPTTimeSourceInferred; rr.confidence=m.confidence; rr.timezone=@"Asia/Shanghai"; rr; })
                : [JGPTTimeRef unknown];
            // 原文回溯：验证 sourceMessageIds 是否真实存在
            BOOL verified = NO;
            if (m.sourceMessageIds.count) {
                NSArray *found = [store historyEntriesForMessageKeys:m.sourceMessageIds chat:self.chatID];
                verified = (found.count > 0);
                if (!verified) r.disambiguation = @"来源消息 ID 在库里不存在（无法回溯原文），谨慎采信";
            }
            r.sourceVerified = verified;
            // 时间过滤
            if (timeRange.anchor > 0 && timeRange.precision != JGPTTimePrecisionUnknown && r.time.anchor > 0) {
                if (r.time.anchor < timeRange.anchor - 86400*30 || r.time.anchor > timeRange.anchor + 86400*30) continue;
            }
            r.relevance = MIN(1.0, (backends & JGPTSearchBackendKeyword)
                              ? XMKeywordHits(m.content, query) * 0.2 + m.confidence * 0.3
                              : m.confidence * 0.5);
            [out addObject:r];
        }
    }

    // ---- 排序：相关性 + 时间近因 + 置信度 + 有效态 + 原文在 ----
    [out sortUsingComparator:^NSComparisonResult(JGPTSearchResult *a, JGPTSearchResult *b) {
        // 语义/相关性不得覆盖“事实状态”：原文（事实源）优先于低置信记忆；过期/未验证靠后
        double sa = a.relevance*0.4 + a.confidence*0.3 + (a.sourceVerified?0.2:0.0) + (a.isStale?0.0:0.1);
        double sb = b.relevance*0.4 + b.confidence*0.3 + (b.sourceVerified?0.2:0.0) + (b.isStale?0.0:0.1);
        if (fabs(sa - sb) > 1e-6) return sa > sb ? NSOrderedAscending : NSOrderedDescending;
        // 时间近因（有时间的靠前）
        if (a.time.anchor != b.time.anchor) return a.time.anchor > b.time.anchor ? NSOrderedAscending : NSOrderedDescending;
        return NSOrderedSame;
    }];
    if (limit > 0 && (NSInteger)out.count > limit) out = [[out subarrayWithRange:NSMakeRange(0, limit)] mutableCopy];
    return out;
}

- (NSArray<JGPTContextCandidate *> *)contextCandidates:(NSArray<JGPTSearchResult *> *)results
                                             tokenBudget:(NSInteger)tokenBudget {
    NSMutableArray<JGPTContextCandidate *> *out = [NSMutableArray array];
    NSInteger used = 0;
    for (JGPTSearchResult *r in results) {
        // 过滤：过期 / 未验证来源 / 低置信推断，避免把无关或不确定材料塞进上下文
        if (r.isStale || (!r.sourceVerified && [r.kind isEqualToString:@"memory"])) continue;
        if ([r.kind isEqualToString:@"memory"] && r.confidence < 0.4) continue; // 低置信推断不进上下文
        JGPTContextCandidate *c = [JGPTContextCandidate new];
        c.result = r;
        c.tokenEstimate = XMTokEst(r.content) + 8;
        c.why = [NSString stringWithFormat:@"kind=%@ rel=%.2f conf=%.2f verified=%@",
                 r.kind, r.relevance, r.confidence, r.sourceVerified ? @"是" : @"否"];
        [out addObject:c];
        used += c.tokenEstimate;
        if (tokenBudget > 0 && used >= tokenBudget) break; // 预算到了就停（不塞爆）
    }
    return out;
}

- (NSDictionary *)diagnostics {
    JGPTMemoryStore *store = [self store];
    return @{
        @"chat": self.chatID ?: @"",
        @"historyCount": @([store historyFor:self.chatID].count),
        @"activeMemories": @([store activeItemsForChatID:self.chatID].count),
        @"embeddingEnabled": @(self.embeddingAdapter != nil),
    };
}

@end

@implementation JGPTSearchIndex (Embedding)
// embeddingAdapter 由外部注入 JGPTEmbeddingAdapter 实现；nil = 不启用语义检索（不假装支持）
@end
