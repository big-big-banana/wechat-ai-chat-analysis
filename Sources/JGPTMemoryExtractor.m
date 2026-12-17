#import "JGPTMemoryExtractor.h"
#import "JGPTClient.h"
#import "JGPTCommon.h"
#import "JGPTTimeSemantics.h"

// 只提取「对话里明确说了 / 明确做了」的信息，不推测没出现的细节。
// 事实和推断分开：能确定对方说了/做了什么 → 事实类（confidence 按证据强弱给 0.7~1.0）；
// 只是"感觉 ta 可能…" → 只能进 Inference 类，confidence 上限 0.8，不允许混进事实类。
static NSString * const kExtractSystem =
    @"你只输出 JSON。任务：从下面这段微信对话里，提取值得长期记住的信息，"
    @"类型限以下六种：profile（对方是谁、什么身份）、preference（兴趣爱好、喜好/讨厌什么）、"
    @"event（发生的具体事件，尽量带时间）、promise（对方答应/承诺过的事）、"
    @"state（对方目前处于什么状态，比如最近很忙/情绪不好，是会随时间变化的）、"
    @"inference（你对对方的推断，比如『感觉 ta 有点敷衍』，这类永远标成 inference，不许当成事实）。"
    @"只提取对话里真的出现过的信息，对话没提到的细节一律不要编造；无法确认就宁可少提取，不要硬凑。"
 @"重要（时间语义）：每行开头的[月/日 时:分]是该条消息的发送时间。“昨天/上周/上个月/刚才/最近”等相对时间，一律以【该行自己的发送时间】为基准解析，绝不能用当前提问时间或导入时间；解析结果填进 timeRef（anchor=Unix秒，precision 取粒度，推断出来的标 source=inferred、confidence 上限 0.8；没把握就 anchor 留 0、precision=unknown，不编造）。"
    @"输出格式：{\"items\":[{\"type\":\"profile|preference|event|promise|state|inference\","
    "\"content\":\"一句话，不带『我感觉』这类犹豫语气（inference 类可以带）\","
    "\"confidence\":0.0~1.0,\"sourceMessageIds\":[\"对应消息的 messageKey，没有就给空数组\"],"
    "\"occurredAt\":\"可空，ISO 时间或空字符串\"}]}\n"
    @"没有可提取的就输出 {\"items\":[]}。";

static NSString *XMFormatTranscript(NSArray<NSDictionary *> *transcript) {
    NSMutableArray *lines = [NSMutableArray array];
    for (NSDictionary *m in transcript) {
        NSString *role = [JGPTString(m[@"role"]) isEqualToString:@"assistant"] ? @"我" : @"对方";
        NSString *content = JGPTString(m[@"content"]);
        if (!content.length) continue;
        NSString *key = JGPTString(m[@"messageKey"]);
        // P3.1：每行带上该消息的发送时间（[M月d日 HH:mm]），作为相对时间解析基准；
        // 缺 timestamp 的旧数据标「无时间」，不用导入/当前时间伪造
        double ts = JGPTDouble(m[@"timestamp"]);
        NSString *when;
        if (ts > 0) {
            NSDateFormatter *df = [NSDateFormatter new];
            df.dateFormat = @"M月d日 HH:mm"; df.locale = [NSLocale localeWithLocaleIdentifier:@"zh_CN"];
            when = [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
        } else when = @"无时间";
        NSString *prefix = [NSString stringWithFormat:@"[%@] %@：", when, role];
        if (key.length) [lines addObject:[NSString stringWithFormat:@"%@%@  （messageKey: %@）", prefix, content, key]];
        else [lines addObject:[NSString stringWithFormat:@"%@%@", prefix, content]];
    }
    return [lines componentsJoinedByString:@"\n"];
}

@implementation JGPTMemoryExtractor

// occurredAt 是可选字段，模型给不给、给什么格式都不保证；
// 只认几种最常见格式，认不出来就置 0（表示"未知时间"），不影响记忆本身成立。
+ (NSTimeInterval)parseOccurredAt:(NSString *)ts {
    if (!ts.length) return 0;
    NSArray *formats = @[@"yyyy-MM-dd'T'HH:mm:ssZ", @"yyyy-MM-dd HH:mm", @"yyyy-MM-dd"];
    for (NSString *f in formats) {
        NSDateFormatter *df = [NSDateFormatter new];
        df.dateFormat = f;
        df.locale = [NSLocale localeWithLocaleIdentifier:@"en_US_POSIX"];
        NSDate *d = [df dateFromString:ts];
        if (d) return [d timeIntervalSince1970];
    }
    return 0;
}

+ (void)extractFromTranscript:(NSArray<NSDictionary *> *)transcript
                       chatID:(NSString *)chatID
                     existing:(NSArray<JGPTMemoryItem *> *)existingActiveMemories
                   completion:(void (^)(NSArray<JGPTMemoryItem *> *candidates, NSError *error))completion {
    if (!transcript.count) {
        if (completion) completion(@[], nil);
        return;
    }

    NSString *existingHint = @"";
    if (existingActiveMemories.count) {
        NSMutableArray *lines = [NSMutableArray array];
        for (JGPTMemoryItem *m in existingActiveMemories) {
            [lines addObject:[NSString stringWithFormat:@"[%@] %@", @(m.type), m.content]];
        }
        existingHint = [NSString stringWithFormat:@"【已知的活跃记忆】\n%@  （不要重复提取这些，除非有新证据要更新/替代它们）\n", [lines componentsJoinedByString:@"\n"]];
    }

    NSString *userPrompt = [NSString stringWithFormat:
        @"会话对象 ID：%@（仅用于区分不同联系人，不需要出现在提取结果里）\n%@【对话记录】\n%@",
        chatID, existingHint, XMFormatTranscript(transcript)];

    [[JGPTClient shared] chatWithSystem:kExtractSystem user:userPrompt laneName:@"memory" temperature:-1 maxTokens:0
                            completion:^(NSDictionary *json, NSString *raw, NSError *error) {
        if (error) {
            JGPTLog(@"[长期记忆] 提取调用失败：%@", error.localizedDescription);
            if (completion) completion(@[], error);
            return;
        }
        NSString *content = [JGPTClient extractMessageContent:json];
        NSDictionary *parsed = content ? [JGPTClient parseJSONLoose:content] : nil;
        if (!parsed && raw) parsed = [JGPTClient parseJSONLoose:raw];
        NSArray *items = parsed[@"items"];
        if (![items isKindOfClass:[NSArray class]]) items = @[];

        NSMutableArray *candidates = [NSMutableArray array];
        for (id raw in items) {
            if (![raw isKindOfClass:[NSDictionary class]]) continue;
            JGPTMemoryItem *m = [[JGPTMemoryItem alloc] init];
            m.chatID = chatID;
            m.content = JGPTString(raw[@"content"]);
            if (!m.content.length) continue; // 空内容直接丢弃，不强行凑数

            NSString *typeStr = JGPTString(raw[@"type"]).lowercaseString;
            m.type = JGPTMemoryTypeProfile;
            if ([typeStr isEqualToString:@"preference"]) m.type = JGPTMemoryTypePreference;
            else if ([typeStr isEqualToString:@"event"]) m.type = JGPTMemoryTypeEvent;
            else if ([typeStr isEqualToString:@"promise"]) m.type = JGPTMemoryTypePromise;
            else if ([typeStr isEqualToString:@"state"]) m.type = JGPTMemoryTypeState;
            else if ([typeStr isEqualToString:@"inference"]) m.type = JGPTMemoryTypeInference;

            m.isModelInference = (m.type == JGPTMemoryTypeInference);
            double conf = [raw[@"confidence"] doubleValue];
            if (conf < 0 || conf > 1) conf = m.isModelInference ? 0.5 : 0.7; // 没给或给歪了，给个保守默认值
            if (m.isModelInference && conf > 0.8) conf = 0.8; // 推断类硬性上限，防止模型自己把推断报成 0.95
            m.confidence = conf;

            NSArray *ids = raw[@"sourceMessageIds"];
            m.sourceMessageIds = [ids isKindOfClass:[NSArray class]] ? ids : @[];

            m.occurredAt = [self parseOccurredAt:JGPTString(raw[@"occurredAt"])];
            // P3.1：解析模型给的 timeRef（更结构化的时间）；缺/错就退回 occurredAt，不编造
            NSDictionary *tr = [raw[@"timeRef"] isKindOfClass:[NSDictionary class]] ? raw[@"timeRef"] : nil;
            if (tr.count) {
                double anchor = [tr[@"anchor"] doubleValue];
                if (anchor > 0 && m.occurredAt <= 0) m.occurredAt = anchor; // 只补 occurredAt 主字段，保持兼容
            }

            m.createdAt = [[NSDate date] timeIntervalSince1970];
            m.status = JGPTMemoryStatusActive;

            [candidates addObject:m];
        }

        JGPTLog(@"[长期记忆] 提取完成 会话=%@ 候选=%lu", chatID, (unsigned long)candidates.count);
        if (completion) completion(candidates, nil);
    }];
}

@end
