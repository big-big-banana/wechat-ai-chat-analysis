#import "JGPTPrompts.h"
#import "JGPTModels.h"
#import "JGPTContextPackage.h"
#import "JGPTSearchIndex.h"        // JGPTSearchResult
#import "JGPTQueryUnderstanding.h" // JGPTQueryUnderstanding

// P4.5：把检索结果 + 查询理解里的「结构化语义提示」渲染成一段 Prompt 文本。
//   - searchedResults：逐条渲染（原文/记忆内容 + 来源 messageKey + 时间 + 置信度 + 来源是否验证 + 歧义说明）。
//   - queryUnderstanding 的 references/constraints/ambiguity：按【语义】提示（指代未消解 / 排除限定 / 歧义），
//     不当成检索关键词，也不伪造消解结果；只在有值时出现。
//   - 若检索结果与长期记忆/历史重复，Builder 已去重，这里不再二次去重（避免与已去重的包矛盾）。
//   - 返回空串表示本包没有这类内容（旧调用方/无检索时不受影响）。
static NSString *XMRenderSearchAndHints(JGPTContextPackage *pkg) {
    NSMutableString *out = [NSMutableString string];
    // 1) 检索结果（相关历史 / 相关记忆）
    if (pkg.searchedResults.count) {
        [out appendString:@"【相关历史（检索）】\n"];
        for (JGPTSearchResult *r in pkg.searchedResults) {
            if (!r) continue;
            NSString *label = [r.kind isEqualToString:@"memory"] ? @"记忆" : @"历史消息";
            NSString *src = r.sourceIds.count ? [r.sourceIds componentsJoinedByString:@","] : @"(无来源)";
            NSString *time = (r.time && r.time.anchor > 0) ? r.time.displayString : @"时间未知";
            NSMutableString *line = [NSMutableString stringWithFormat:@"· [%@] %@", label, (r.content ?: @"")];
            [line appendFormat:@"  （来源:%@｜时间:%@｜置信度:%.2f｜原文已验证:%@）",
             src.length ? src : @"无", time, r.confidence, (r.sourceVerified ? @"是" : @"否")];
            if (r.subjectID.length) [line appendFormat:@"｜主体ID:%@",r.subjectID];
            else [line appendString:@"｜主体未知"];
            if (r.disambiguation.length) [line appendFormat:@"｜歧义:%@", r.disambiguation];
            [out appendString:[line stringByAppendingString:@"\n"]];
        }
        [out appendString:@"\n"];
        [out appendString:@"以上是检索到的「相关历史/记忆」，作为判断的补充语境；原文已验证仅表示来源可回溯，不能证明说法或模型总结真实；"
                           @"为否或有歧义标注的，谨慎采信、不要当确定事实；不要复述这些原文。\n"];
    }
    // 2) 查询理解里的语义提示（references/constraints/ambiguity，按语义，不当关键词）
    JGPTQueryUnderstanding *u = pkg.queryUnderstanding;
    if (u) {
        NSMutableArray *hints = [NSMutableArray array];
        if (u.references.count)  [hints addObject:[NSString stringWithFormat:@"指代未消解（%@）：需结合上下文判断指谁", [u.references componentsJoinedByString:@","]]];
        if (u.constraints.count) [hints addObject:[NSString stringWithFormat:@"用户带限定/排除（%@）：判断时注意排除被否定的对象", [u.constraints componentsJoinedByString:@","]]];
        if (u.ambiguity.count)   [hints addObject:[NSString stringWithFormat:@"存在歧义（%@）：不要自行消除歧义、不要脑补", [u.ambiguity componentsJoinedByString:@","]]];
        if (hints.count) {
            [out appendString:@"【理解提示】\n"];
            for (NSString *h in hints) [out appendFormat:@"· %@\n", h];
            [out appendString:@"\n"];
        }
    }
    return [out copy];
}

// 老签名保留做转发（目前没有外部调用者，纯粹为了将来若有其它模块直接拼 Prompt
// 时不会瞬间全挂；统一推荐走 WithPackage 版本）
static JGPTContextPackage *XMPkgFromLegacy(NSString *chatID, NSString *current, NSString *history, JGPTMemoryNote *note) {
    JGPTContextPackage *p = [[JGPTContextPackage alloc] init];
    p.chatID = chatID;
    p.currentMessage = current;
    p.history = history ?: @"";
    p.memoryNote = note;
    p.taskType = JGPTContextTaskJudge;
    p.currentMessageWasDeduplicated = NO;
    return p;
}

@implementation JGPTPrompts

+ (NSArray<NSString *> *)toneNames {
    return @[@"高情商话术", @"贴吧老哥", @"拒绝加班", @"卑微乙方", @"稳如老狗",
             @"已读乱回", @"鱼塘主", @"职场黑话", @"阴阳怪气", @"情绪价值",
             @"夸夸", @"讨好型人格", @"狗头军师", @"嘴硬心软", @"惜字如金"];
}

+ (NSArray<NSString *> *)riskLevels {
    return @[@"几乎无风险", @"轻微", @"需要留意", @"偏敏感", @"高风险", @"极易踩雷"];
}

+ (NSArray<NSString *> *)strategies {
    return @[@"承接", @"推进", @"降温", @"试探", @"共情", @"给台阶", @"转移话题"];
}

+ (NSArray<NSString *> *)actionCandidates {
    return @[@"接住情绪回应情感", @"先确认再给建议", @"轻松带过不深聊",
             @"直接给结论", @"约下一次见面", @"先不回，稍后再接", @"道歉并给补救方案"];
}

+ (NSArray<NSString *> *)humanIntents {
    return @[@"求回应求陪伴", @"想确认你在不在乎", @"随口闲聊", @"在试探边界",
             @"表达不满", @"有事相求", @"分享喜悦", @"单纯通知"];
}

+ (NSString *)judgeSystemPrompt {
    return @"你是一个只输出 JSON 的对话分析师。"
           @"分析微信里对方刚发来的一条消息：真实意图、情绪、风险、这一轮该怎么接。"
           @"只基于用户给出的对话与记忆，不编造未出现的事实。"
           @"输出严格为 JSON 对象，不要 Markdown、不要解释。";
}

+ (NSString *)judgeUserPrompt:(NSString *)text
                     history:(NSString *)history
                        note:(JGPTMemoryNote *)note
                     contact:(NSString *)contact
                       group:(BOOL)isGroup {
    return [self judgeUserPromptWithPackage:XMPkgFromLegacy(nil, text, history, note) contact:contact group:isGroup];
}

+ (NSString *)judgeUserPromptWithPackage:(JGPTContextPackage *)pkg
                                 contact:(NSString *)contact
                                   group:(BOOL)isGroup {
    NSMutableString *p = [NSMutableString string];
    [p appendString:@"【场景】微信 "];
    [p appendString:isGroup ? @"群聊" : @"私聊"];
    if (contact.length) [p appendFormat:@"，对方：%@", contact];
    [p appendString:@"\n"];

    NSString *brief = [pkg.memoryNote brief];
    if (brief.length && !pkg.longTermMemories.count) [p appendFormat:@"【旧相处笔记（未经原文校验，仅供参考，不作为事实；原文优先）】\n%@\n", brief];
    if (pkg.history.length) [p appendFormat:@"【最近对话】\n%@\n", pkg.history];
    // 结构化长期记忆（第一阶段之后新增的事实库），和旧的整段摘要【相处笔记】并存：
    // 事实类单独一段（明确告诉模型这是"之前确认过的事"，可以当判断依据），
    // 推断类（如果这次任务带的话）单独再一段，标注清楚"只是推测，不确定"
    if (pkg.longTermMemories.count) {
        [p appendString:@"【历史记忆候选（原文可回溯，仍需以原文、主体和时间核实）】\n"];
        for (JGPTMemoryItem *m in pkg.longTermMemories) [p appendFormat:@"· %@（主体ID:%@；来源:%@）\n",m.content,m.subjectID ?: @"未知",[m.sourceMessageIds componentsJoinedByString:@","]];
        [p appendString:@"\n"];
    }
    if (pkg.longTermInferences.count) {
        [p appendString:@"【对 ta 的一些推测（不确定，仅作参考，别当事实用）】\n"];
        for (JGPTMemoryItem *m in pkg.longTermInferences) [p appendFormat:@"· %@\n", m.content];
        [p appendString:@"\n"];
    }
    // P4.5：检索到的相关历史/记忆 + 查询理解的语义提示（有则注入，无则不加，旧包不受影响）
    NSString *searchBlock = XMRenderSearchAndHints(pkg);
    if (searchBlock.length) [p appendString:searchBlock];
    // currentMessage 是「对方刚发来的那一条」，历史里已经确认不含它（Builder 做过去重），
    // 这里直接放，不用再判断一次「它是不是已经在 history 里了」
    [p appendFormat:@"【对方刚发来】%@\n", pkg.currentMessage ?: @""];
    // 明确告诉模型：上面几块是「背景材料」，不是要你复述/总结的对象；
    // 任务是基于它们做判断，输出必须落在 JSON 字段里，而不是把对话原文搬回去。
    [p appendString:@"以上【相处笔记】【最近对话】【历史记忆候选（原文可回溯，仍需以原文、主体和时间核实）】都只是背景材料，帮你理解语境，不是要你复述、总结或引用它们；"
                    @"「对 ta 的一些推测」那段更是要小心，那只是猜测，不能当成事实去下判断。"
                    @"你的任务是先读懂【对方刚发来】这一条（结合前面的对话判断 ta 此刻真正在说的是什么），再回答下面的 JSON 字段；不要把对话内容本身当答案写出来。\n"];

    // humanRead 第一个写：插件是流式解析，用户能看着这几句一点点长出来。
    [p appendString:@"\n【输出 JSON 字段】（严格按下面顺序输出）\n"
                    @"humanRead: 先写这一项。3~5 句读心，像朋友私下分析，直接说对方的状态和潜台词、该怎么拿捏分寸，不评价用户\n"
                    @"intent: 从这些里选一个最贴近的："];
    [p appendString:[[self humanIntents] componentsJoinedByString:@" / "]];
    [p appendString:@"\nintentOptions: [{\"label\":意图,\"prob\":0~1}]，2~4 项，prob 之和约等于 1\n"
                    @"mood: 对方此刻情绪，4~8 字\n"
                    @"risk: 0~10 的数字，回错话的代价（危险等级）\n"
                    @"riskOptions: [{\"label\":风险描述,\"prob\":0~1}]，2~3 项\n"
                    @"action: 这一轮最佳动作，短句\n"
                    @"actionOptions: [{\"label\":动作,\"prob\":0~1}]，2~4 项\n"
                    @"strategy: 从这些里选："];
    [p appendString:[[self strategies] componentsJoinedByString:@" / "]];
    [p appendString:@"\nshouldReply: \"立刻回\" 或 \"先想清楚再回\"\n"
                    @"shouldReplyOptions: [{\"label\":\"立刻回\",\"prob\":0~1},{\"label\":\"先想清楚再回\",\"prob\":0~1}]，两项之和约等于 1\n"
                    @"blocks: 3~5 条要点短句数组\n"];
    return p;
}

+ (NSString *)humanReadPrompt:(NSString *)text
                      history:(NSString *)history
                         note:(JGPTMemoryNote *)note
                      contact:(NSString *)contact {
    NSMutableString *p = [NSMutableString stringWithString:@"你是很懂人心的真人，正在微信里看一段对话。\n"];
    if (note.relation.length) [p appendFormat:@"和对方的关系：%@。读懂对方时一定带上这层关系（亲人/伴侣/领导/陌生人，分寸完全不同）。\n", note.relation];
    NSString *brief = [note brief];
    if (brief.length) [p appendFormat:@"【旧相处笔记（未经原文校验，仅供参考，不作为事实；原文优先）】\n%@\n", brief];
    if (history.length) [p appendFormat:@"最近对话：\n%@\n", history];
    if (contact.length) [p appendFormat:@"对方称呼：%@\n", contact];
    [p appendFormat:@"现在对方发来：「%@」\n", text];
    [p appendString:@"请像真人一样、从多个方面判断后，给我几句「读心」，不要说教、不要客套、不要评价我。\n"
                    @"硬性要求：只基于上面最近对话和相处笔记里【确有的信息】分析；对方没提到的具体细节一律不许脑补或假设，宁可写\"感觉是…\"也不能编造情节。\n"
                    @"起笔直接进入对方此刻的状态或这句话的分量，讲清：ta 此刻的状态和语气、这句话的潜台词、我们之间该拿捏的分寸、最适合怎么回、最不该踩的雷。两三个短句，像朋友私下分析。\n"];
    return p;
}

+ (NSString *)draftPrompt:(JGPTJudgeResult *)result
                    note:(JGPTMemoryNote *)note
                 history:(NSString *)history
                    tones:(NSArray<NSString *> *)tones
                  realTone:(BOOL)realTone
                    count:(NSInteger)count {
    JGPTContextPackage *pkg = XMPkgFromLegacy(result.chatID, result.sourceText, history, note);
    pkg.taskType = JGPTContextTaskDraft;
    return [self draftPromptWithResult:result package:pkg tones:tones realTone:realTone count:count];
}

+ (NSString *)draftPromptWithResult:(JGPTJudgeResult *)result
                             package:(JGPTContextPackage *)pkg
                               tones:(NSArray<NSString *> *)tones
                             realTone:(BOOL)realTone
                                count:(NSInteger)count {
    if (count < 1) count = 4;
    if (count > 10) count = 10;
    NSMutableString *p = [NSMutableString string];
    [p appendFormat:@"你在替用户在微信里回消息。写 %ld 条可以直接发送的回复。\n", (long)count];
    if (tones.count) [p appendFormat:@"人设/话术方向：%@\n", [tones componentsJoinedByString:@"、"]];
    if (realTone) [p appendString:@"话术只定方向，落笔要像用户自己说话：短句、口语、少标点堆叠、不用书面语，不要每条都带表情。\n"];
    // 判断层结论直接来自 result（同一份对象），不走 history 通道 ——
    // 避免「历史里已经含了这条回复的旧版本」和「判断字段又复述一遍」的双重信息
    if (result.intent.length) [p appendFormat:@"对方意图：%@；情绪：%@；风险：%.0f/10\n", result.intent, result.mood ?: @"", result.risk];
    if (result.action.length) [p appendFormat:@"这一轮最佳动作：%@\n", result.action];
    if (result.humanRead.length) [p appendFormat:@"读心结论：%@\n", result.humanRead];
    if ([pkg.memoryNote brief].length && !pkg.longTermMemories.count) [p appendFormat:@"旧相处笔记（未经原文校验，仅供参考，不作为事实；原文优先）：\n%@\n", [pkg.memoryNote brief]];
    if (pkg.history.length) [p appendFormat:@"最近对话：\n%@\n", pkg.history];
    if (pkg.longTermMemories.count) {
        [p appendString:@"历史记忆候选（原文可回溯；不保证当前仍成立，也不一定关于对方）：\n"];
        for (JGPTMemoryItem *m in pkg.longTermMemories) [p appendFormat:@"· %@（主体ID:%@；来源:%@）\n",m.content,m.subjectID ?: @"未知",[m.sourceMessageIds componentsJoinedByString:@","]];
    }
    if (pkg.longTermInferences.count) {
        [p appendString:@"对 ta 的一些推测（不确定，写回复时别太当真）：\n"];
        for (JGPTMemoryItem *m in pkg.longTermInferences) [p appendFormat:@"· %@\n", m.content];
    }
    // P4.5：检索到的相关历史/记忆 + 查询理解语义提示（有则注入，无则不加）
    NSString *draftSearchBlock = XMRenderSearchAndHints(pkg);
    if (draftSearchBlock.length) [p appendString:draftSearchBlock];
    if (result.sourceText.length) [p appendFormat:@"要回的消息：「%@」\n", result.sourceText];
    // 明确「背景材料 vs 要回的话」的边界，防止模型把整段历史/读心结论
    // 当成回复内容本身吐出来（重复上下文、忽视「要回的消息」这一条）
    [p appendString:@"「相处笔记」「最近对话」「之前确认过的事实」「对 ta 的一些推测」「对方意图/情绪/风险/读心结论」都只是帮你判断语境的背景，不是回复内容本身；\n"
                    @"回复必须针对「要回的消息」这一条直接写，不要复述、总结或引用上面的对话和分析。\n"];
    if ([result.shouldReply containsString:@"先想清楚"])
        [p appendFormat:@"判断层认为这条可以先想清楚再回：%ld 条都要给，但不要急着推进关系。\n", (long)count];
    // 流式输出：一行一条，模型边写边出，界面就能逐条冒出来。
    [p appendFormat:@"要求：\n"
                    @"1. 正好 %ld 行，每行一条，风格互不相同（承接/推进/降温/玩笑/认真 轮换），每条 5~30 字；\n"
                    @"2. 不要序号、不要引号、不要解释、不要空行、不要 Markdown、不要 JSON；\n"
                    @"3. 第一行直接就是可以发出去的话。\n", (long)count];
    return p;
}

+ (NSString *)memoryUpdatePrompt:(JGPTMemoryNote *)note transcript:(NSString *)transcript {
    NSMutableString *p = [NSMutableString string];
    [p appendString:@"你在维护一份微信联系人的相处笔记。根据新增对话，增量更新笔记。\n"];
    [p appendString:@"只改有依据的部分；没有新信息的字段保持原样；不要清空已有内容；不要编造。\n"];
    NSString *brief = [note brief];
    if (brief.length) [p appendFormat:@"【现有笔记】\n%@\n", brief];
    [p appendFormat:@"【新增对话】\n%@\n", transcript];
    [p appendString:@"输出严格 JSON，字段：relation, about, between, topics, recent, recentSummary, theirState, promises, portrait, myStyle。"
                    @"每个字段都是一段简短中文，没有就留空字符串。\n"];
    return p;
}

+ (NSString *)closingKeywords {
    return @"晚安,睡了,去忙,先这样,回头聊,拜拜,再见,不聊了,下线,洗澡,吃饭去";
}

@end
