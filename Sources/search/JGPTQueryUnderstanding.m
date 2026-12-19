#import "JGPTQueryUnderstanding.h"
#ifdef __has_include
#if __has_include(<UIKit/UIKit.h>)
#import <UIKit/UIKit.h>
#endif
#endif
#ifdef JGPT_BUILD_MODEL_QUERY // tweak 里定义；纯 Foundation 测试不定义
#import "JGPTClient.h"
#import "JGPTConfig.h"
#endif

#pragma mark - 规则词表（保守：只处理确定性子集，歧义全保留）

static NSArray<NSString *> *XMRelativeWords(void) {
    static NSArray *w = nil;
    if (!w) w = @[@"昨天",@"前天",@"今天",@"明天",@"后天",@"上周",@"上个月",@"去年",
                  @"下周",@"下个月",@"明年",@"刚才",@"刚刚",@"最近",@"之前",@"以前",@"后来",@"当时",@"过几天"];
    return w;
}
// 否定/纠正类限定词（→ constraints，不改变语义、只记录"用户在排除什么"）
static NSArray<NSString *> *XNNegationWords(void) {
    static NSArray *w = nil;
    if (!w) w = @[@"不是",@"并非",@"没有",@"不喜",@"戒",@"不再",@"取消",@"没去",@"没做",@"改期"];
    return w;
}
// 指代/代词（→ references，记录但不自动消解）
static NSArray<NSString *> *XMReferenceWords(void) {
    static NSArray *w = nil;
    if (!w) w = @[@"他",@"她",@"对方",@"那个人",@"上次那个",@"更早之前那个",@"那件事",@"这件事"];
    return w;
}
// 状态变化意图（准备/打算/完成/取消 → 影响"是否过期"判断）
static NSArray<NSString *> *XMStatusWords(void) {
    static NSArray *w = nil;
    if (!w) w = @[@"准备",@"打算",@"计划",@"已经",@"完成了",@"取消了",@"考完",@"戒了",@"出院",@"分手"];
    return w;
}

static BOOL XMSubstr(NSString *q, NSArray<NSString *> *words) {
    for (NSString *w in words) if ([q containsString:w]) return YES;
    return NO;
}
static NSString *XMFirstr(NSString *q, NSArray<NSString *> *words) {
    for (NSString *w in words) if ([q containsString:w]) return w;
    return nil;
}

@implementation JGPTQueryUnderstanding
- (NSDictionary *)dictionary {
    NSMutableDictionary *d = [NSMutableDictionary dictionary];
    d[@"intent"] = self.queryIntent ?: @"unknown";
    d[@"entities"] = self.entities ?: @[];
    d[@"topic"] = self.topic ?: @"";
    d[@"rawRelativeTime"] = self.rawRelativeTime ?: @"";
    d[@"references"] = self.references ?: @[];
    d[@"constraints"] = self.constraints ?: @[];
    d[@"ambiguity"] = self.ambiguity ?: @[];
    d[@"confidence"] = @((double)self.confidence);
    d[@"usedModel"] = @(self.usedModel);
    if (self.timeRange.anchor > 0) d[@"timeRange"] = [self.timeRange dictionary];
    return d;
}
@end

@implementation JGPTQueryUnderstandingBuilder

+ (JGPTQueryUnderstanding *)understandRule:(NSString *)query
                              referenceTime:(NSTimeInterval)ref
                                   timezone:(NSString *)tz {
    JGPTQueryUnderstanding *u = [JGPTQueryUnderstanding new];
    u.usedModel = NO;
    u.entities = @[];
    u.references = @[];
    u.constraints = @[];
    u.ambiguity = @[];
    u.confidence = 0.7; // 规则模式上限 0.7（不冒充模型语义）
    u.queryIntent = @"unknown";
    if (!query.length) return u;

    NSMutableSet *refs = [NSMutableSet set];
    NSMutableSet *cons = [NSMutableSet set];
    NSMutableSet *amb = [NSMutableSet set];

    // 1) 相对时间（基准 = 提问时刻 ref，绝不等于消息发送时刻）
    NSString *rw = XMFirstr(query, XMRelativeWords());
    if (rw) {
        u.rawRelativeTime = rw;
        u.timeRange = [JGPTRelativeTime resolve:rw referenceTime:ref timezone:tz];
        // "今天/刚才" 这类"当下词"在"提问时刻"基准下 = 提问当天；记录歧义（可能指发消息那天）
        if ([rw isEqualToString:@"今天"] || [rw isEqualToString:@"刚才"] || [rw isEqualToString:@"刚刚"]) {
            [amb addObject:@"‘今天/刚才’以提问时刻为准，可能本意指某条历史消息当天，存在歧义"];
            u.confidence = 0.5;
        }
    } else {
        u.timeRange = [JGPTTimeRef unknown];
    }

    // 2) 指代（记录，不消解 → 也进 ambiguity）
    NSString *refHit = XMFirstr(query, XMReferenceWords());
    if (refHit) { [refs addObject:refHit]; [amb addObject:[NSString stringWithFormat:@"指代『%@』未消解，需上下文", refHit]]; }
    for (NSString *w in @[@"他",@"她"]) if ([query containsString:w]) [refs addObject:w];

    // 3) 否定 / 纠正（→ constraints）
    for (NSString *w in XNNegationWords()) if ([query containsString:w]) [cons addObject:w];
    if (cons.count) [amb addObject:@"含否定/纠正限定，检索时应排除被否定的对象"];

    // 4) 状态变化意图
    NSString *st = XMFirstr(query, XMStatusWords());
    if (st) {
        u.queryIntent = ([st isEqualToString:@"准备"] || [st isEqualToString:@"打算"] || [st isEqualToString:@"计划"])
            ? @"plan" : (XMSubstr(query, @[@"完成",@"已经",@"考完",@"戒了",@"取消"]) ? @"completed-or-cancelled" : @"status-change");
    } else if (rw && [JGPTRelativeTime isPastTense:rw]) {
        u.queryIntent = @"recall-event"; // "上周/上个月/去年" + 无状态词 = 回忆过去事件
    } else if (query.length && XMSubstr(query, @[@"有没有",@"是否",@"是不是",@"呢"])) {
        u.queryIntent = @"verify-fact";
    }
    if ([u.queryIntent isEqualToString:@"unknown"] && !st && !rw) u.queryIntent = @"recall-event";

    // 5) 意图里的时间 + 状态冲突 → 明确 ambiguity（你的场景 7/8：准备 vs 完成）
    if (st && ([u.queryIntent isEqualToString:@"plan"] || [u.queryIntent isEqualToString:@"completed-or-cancelled"])) {
        [amb addObject:@"‘准备/打算’ 与 ‘已经完成/取消’ 可能并存为不同时间的状态，检索应按时间序判，不判成单一事实"];
    }

    u.references = [refs allObjects];
    u.constraints = [cons allObjects];
    u.ambiguity = [amb allObjects];
    u.topic = query.length > 12 ? [query substringToIndex:12] : query;
    return u;
}

// 模型模式：有 Key 才走，失败/无 Key 回落规则（绝不假装语义）
+ (void)understand:(NSString *)query
        referenceTime:(NSTimeInterval)ref
             timezone:(NSString *)tz
           chatID:(NSString *)chatID
         completion:(void (^)(JGPTQueryUnderstanding *u, NSError *error))completion {
#ifdef JGPT_BUILD_MODEL_QUERY
    JGPTConfig *cfg = [JGPTConfig shared];
    BOOL usable = [cfg currentNeedsKey] ? ([cfg apiKeyPool].count > 0) : YES;
    if (!usable) {
        JGPTQueryUnderstanding *u = [self understandRule:query referenceTime:ref timezone:tz];
        if (completion) completion(u, nil);
        return;
    }
#else
    // 纯规则环境（无模型依赖）：直接回落规则，不假装支持语义
    {
        JGPTQueryUnderstanding *u = [self understandRule:query referenceTime:ref timezone:tz];
        if (completion) completion(u, nil);
        return;
    }
#endif
    NSString *sys = @"你只输出 JSON。任务：解析用户对微信聊天记录的一句提问。"
        "{\"intent\":\"recall-event|verify-fact|status-change|plan|unknown\","
        "\"entities\":[\"人名/地名/事件\"],\"topic\":\"主要话题\","
        "\"rawRelativeTime\":\"原句里的相对时间词，没有给空串\","
        "\"references\":[\"代词/指代，不消解\"],\"constraints\":[\"否定/限定\"],"
        "\"ambiguity\":[\"存在的歧义，不自行消除\"],\"confidence\":0.0~1.0}";
    NSString *user = [NSString stringWithFormat:@"提问：%@（提问时刻 Unix=%.0f，时区 %@）", query, ref, tz ?: @"Asia/Shanghai"];
#ifdef JGPT_BUILD_MODEL_QUERY
    JGPTRequestGuard guard = [JGPTConfig.shared externalGuardForChat:chatID memory:NO];
    [[JGPTClient shared] chatWithSystem:sys user:user laneName:@"query" temperature:-1 maxTokens:0 guard:guard
                              completion:^(NSDictionary *json, NSString *raw, NSError *error) {
        if (error) {
            JGPTQueryUnderstanding *u = [self understandRule:query referenceTime:ref timezone:tz];
            if (completion) completion(u, error); // 模型失败 → 回落规则，但带 error 提示
            return;
        }
        NSString *content = [JGPTClient extractMessageContent:json];
        NSDictionary *parsed = content ? [JGPTClient parseJSONLoose:content] : nil;
        JGPTQueryUnderstanding *u = [self understandRule:query referenceTime:ref timezone:tz]; // 先规则打底
        if ([parsed isKindOfClass:[NSDictionary class]]) {
            u.usedModel = YES;
            u.queryIntent = [parsed[@"intent"] isKindOfClass:[NSString class]] ? parsed[@"intent"] : u.queryIntent;
            u.entities = [parsed[@"entities"] isKindOfClass:[NSArray class]] ? parsed[@"entities"] : u.entities;
            u.topic = [parsed[@"topic"] isKindOfClass:[NSString class]] ? parsed[@"topic"] : u.topic;
            u.constraints = [parsed[@"constraints"] isKindOfClass:[NSArray class]] ? parsed[@"constraints"] : u.constraints;
            u.ambiguity = [parsed[@"ambiguity"] isKindOfClass:[NSArray class]] ? parsed[@"ambiguity"] : u.ambiguity;
            u.confidence = MIN(1.0, [parsed[@"confidence"] doubleValue]);
            NSString *rr = [parsed[@"rawRelativeTime"] isKindOfClass:[NSString class]] ? parsed[@"rawRelativeTime"] : u.rawRelativeTime;
            u.rawRelativeTime = rr;
            u.timeRange = [JGPTRelativeTime resolve:rr referenceTime:ref timezone:tz];
        }
        if (completion) completion(u, nil);
    }];
#else
    (void)sys; (void)user;
    { JGPTQueryUnderstanding *u = [self understandRule:query referenceTime:ref timezone:tz]; if (completion) completion(u, nil); }
#endif
}

@end
