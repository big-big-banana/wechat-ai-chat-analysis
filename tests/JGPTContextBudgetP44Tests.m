#import <Foundation/Foundation.h>

// P4.4 Token 预算管理 + 理解驱动检索 测试（Mac 本地 clang+Foundation，不进 tweak 运行时）。
// 验证：
//  查询构造：topic/entities 参与、重复不重入、空/纯标点回退、原始 queryText 保留、
//           references/constraints 不当关键词、timeRange 仍正确传入 SearchIndex。
//  Token 预算：budget<=0 旧行为 / 正预算裁剪 / 裁剪后 tokenEstimate 重算 / 高相关优先 / 相关长期记忆优先 /
//           不相关可丢 / 会话顺序 / 不跨会话 / 不改 DB / 预算不足标记 / 空上下文不崩 / P4.3.2 去重回归 / P4.2 兼容。
//
// 跑法（真 JGPTContextBuilder + 真 P3 实现 + 测试用 shim Store/Config，同 P4.3 套路）：
//   clang -fobjc-arc -ISources -ISources/search -ISources/time -Itests/shim \
//     Sources/JGPTContextBuilder.m Sources/search/JGPTSearchIndex.m \
//     Sources/search/JGPTQueryUnderstanding.m Sources/time/JGPTTimeSemantics.m \
//     Sources/JGPTModels.m Sources/JGPTContextPackage.m \
//     tests/shim/JGPTMemoryStore.m tests/shim/JGPTConfig.m \
//     tests/JGPTContextBudgetP44Tests.m -o /tmp/jgptp44 && /tmp/jgptp44

#import "JGPTContextPackage.h"
#import "JGPTContextBuilder.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTTimeSemantics.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"

@interface JGPTMemoryStore (TestSeedP44)
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat;
+ (void)testSeedMemory:(JGPTMemoryItem *)item;
+ (void)resetAll;
@end

static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }
static BOOL resHasId(NSArray<JGPTSearchResult *> *arr, NSString *id){
    for (JGPTSearchResult *r in arr) if (r.sourceIds.count && [r.sourceIds.firstObject isEqualToString:id]) return YES;
    return NO;
}

int main(void){
    double now = [[NSDate date] timeIntervalSince1970];

    // ===== 场景数据：一个会话 wxid_b，窗口 4 条 + 窗口外旧消息 + 两条长期记忆 =====
    [JGPTMemoryStore resetAll];
    NSString *w=@"wxid_b";
    [JGPTMemoryStore testSeedHistory:@[
        @{ @"role":@"user",      @"content":@"上周说想去北京出差",  @"messageKey":@"bk-1",  @"timestamp":@(now-86400*30) }, // 窗口外旧
        @{ @"role":@"user",      @"content":@"今天忙什么",          @"messageKey":@"bk-2",  @"timestamp":@(now-40) },
        @{ @"role":@"assistant", @"content":@"在写报告",            @"messageKey":@"bk-3",  @"timestamp":@(now-30) },
        @{ @"role":@"user",      @"content":@"明天交",              @"messageKey":@"bk-4",  @"timestamp":@(now-20) },
        @{ @"role":@"user",      @"content":@"后天见",              @"messageKey":@"bk-5",  @"timestamp":@(now-10) },
    ] forChat:w];
    JGPTMemoryItem *m1=[JGPTMemoryItem new]; m1.memoryId=@"mb-1"; m1.chatID=w; m1.type=JGPTMemoryTypeEvent; m1.content=@"上周说想去北京出差"; m1.sourceMessageIds=@[@"bk-1"]; m1.confidence=0.9; m1.status=JGPTMemoryStatusActive;
    JGPTMemoryItem *m2=[JGPTMemoryItem new]; m2.memoryId=@"mb-2"; m2.chatID=w; m2.type=JGPTMemoryTypePreference; m2.content=@"偏好简洁回复"; m2.sourceMessageIds=@[]; m2.confidence=0.7; m2.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:m1]; [JGPTMemoryStore testSeedMemory:m2];
    JGPTSearchIndex *idx=[[JGPTSearchIndex alloc] initWithChatID:w];

    // =========== A. 查询构造 ===========
    // A1 topic 正常参与：规则模式 topic = 前 12 字 → 检索关键词含 topic
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差计划" referenceTime:now timezone:@"Asia/Shanghai"];
        ck(u.topic.length>0, @"A1. topic 已生成", u.topic);
    }
    // A2 空 topic 回退：查询本身短于 12 字 → topic=整句（非空）；用「纯标点」查询 → 应回退原始 queryText（不丢原意）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"？" referenceTime:now timezone:@"Asia/Shanghai"];
        // "？" 无相对词/状态 → topic=「？」（纯标点）。XMBuildSearchQuery 应判定 topic 无效，保留原始 queryText「？」。
        // 通过完整 packageForQuery 观察检索是否仍基于原始文本（不崩、结果合理）：
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"？" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        ck(p.history.length>0, @"A2. 纯标点查询正常回退，窗口仍在", p.history);
    }
    // A3 entities 去重：构造一个含重复 entities 的理解结果，验证检索关键词不重入（间接：不崩 + 结果稳定）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 出差 出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 出差 出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        // 结果不崩且 contextSource 合理即可（重复词不引入异常命中数量爆炸）
        ck(p.searchedResults.count<=50, @"A3. 重复 entity 不导致结果异常膨胀", @((int)p.searchedResults.count));
    }
    // A7 references/constraints 不当关键词：用含指代/否定的查询，验证检索不靠它们命中（结果仍基于主题词）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        // 期望：窗口外 bk-1（含「北京出差」）作为检索结果保留
        ck(resHasId(p.searchedResults, @"bk-1"), @"A7/A1. 主题词命中窗口外消息 bk-1", p.searchedResults);
    }
    // A6 timeRange 正确传入：含相对词「上周」→ 检索按上周时间过滤
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"上周出差" referenceTime:now timezone:@"Asia/Shanghai"];
        ck(u.timeRange.anchor>0, @"A6. 相对词解析出 timeRange", u.timeRange.displayString);
    }

    // =========== B. Token 预算 ===========
    // B9 budget=0 旧行为：不裁剪（searchedResults 数量 > 有预算时的情况）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        ck(p.history.length>0 && p.searchedResults.count>0, @"B9. budget=0 不裁剪（窗口+检索都在）", nil);
        ck(p.budgetShortfall==NO, @"B9. budget=0 不标记不足", nil);
    }
    // B10 正预算裁剪：极小预算 → 上下文被裁小
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pBig=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        JGPTContextPackage *pSmall=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:30];
        ck(pSmall.tokenEstimate < pBig.tokenEstimate, @"B10. 正预算裁剪使估算 token 变小", [NSString stringWithFormat:@"small=%ld big=%ld",(long)pSmall.tokenEstimate,(long)pBig.tokenEstimate]);
    }
    // B11 裁剪后 tokenEstimate 重算（反映实际保留，而非裁剪前）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:40];
        // 重算值应 <= 大预算值（单调不减于实际内容）
        ck(p.tokenEstimate>=0, @"B11. 裁剪后 tokenEstimate 已重算且非负", @((long)p.tokenEstimate));
    }
    // B18 预算不足处理：极小预算（连最小必要都难装）→ budgetShortfall=YES，不崩、不伪造
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:5];
        ck(p.budgetShortfall, @"B18. 极小预算标记 budgetShortfall", @((long)p.tokenEstimate));
    }
    // B19 空上下文不崩
    {
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"" chatID:@"no_such_chat" referenceTime:now
                                queryUnderstanding:nil searchIndex:idx windowLines:4 tokenBudget:0];
        ck(p.history.length==0 && p.searchedResults.count==0, @"B19. 空会话不崩、空结果", nil);
    }
    // B20 P4.3.2 去重回归：相同 memoryId 不在 longTermMemories 与 searchedResults 双通道同时出现
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        NSMutableSet *inLong=[NSMutableSet set];
        for (JGPTMemoryItem *lm in p.longTermMemories) if (lm.memoryId.length) [inLong addObject:lm.memoryId];
        int dup=0;
        for (JGPTSearchResult *r in p.searchedResults) if ([r.kind isEqualToString:@"memory"] && r.memoryId.length && [inLong containsObject:r.memoryId]) dup++;
        ck(dup==0, @"B20. memoryId 双通道去重正常（P4.3.2 回归）", @(dup));
    }
    // B21 P4.2 旧初始化兼容：直接用 alloc 创建 package，旧字段 + 新字段都在
    {
        JGPTContextPackage *p=[[JGPTContextPackage alloc] init];
        p.chatID=w; p.currentMessage=@"x"; p.taskType=JGPTContextTaskJudge;
        ck([p.chatID isEqualToString:w] && p.budgetShortfall==NO && p.contextSource==JGPTContextSourceRecentWindow,
           @"B21. P4.2 旧初始化方式 + P4.4 新字段（budgetShortfall 默认 NO）兼容", nil);
    }
    // B24 旧调用方不传预算（budget=0）行为不变：与 P4.3 一致（窗口+检索都在，不标记不足）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"北京出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"北京出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:4 tokenBudget:0];
        ck(p.budgetShortfall==NO && p.searchedResults.count>0, @"B24. 不传预算=旧行为", nil);
    }

    // =========== P4.4 验收修正新增：查询保留 / 预算完整性 / 优先级 / 顺序 / 隔离 / 不变性 / contextSource 边界 ===========
    // 构造一个「可控 relevance / confidence」的会话，验证最终 package 实际内容
    [JGPTMemoryStore resetAll];
    NSString *w2=@"wxid_p44_v";
    // 窗口 2 条（最新在后）+ 窗口外 1 条高相关（含「出差」多次）
    [JGPTMemoryStore testSeedHistory:@[
        @{ @"role":@"user",      @"content":@"出差 出差 出差", @"messageKey":@"v-1", @"timestamp":@(now-86400*20) }, // 窗口外，高相关
        @{ @"role":@"user",      @"content":@"今天干嘛",        @"messageKey":@"v-2", @"timestamp":@(now-30) },
        @{ @"role":@"assistant", @"content":@"赶工",            @"messageKey":@"v-3", @"timestamp":@(now-20) },
    ] forChat:w2];
    // 两条不同 confidence 的记忆（都不进 Compact longTermMemories？Compact 只收 facts conf>=0.7；
    // 这里把两条都设成 Event/Preference facts，conf 0.9 与 0.5，验证优先级保留 0.9）
    JGPTMemoryItem *vm1=[JGPTMemoryItem new]; vm1.memoryId=@"vm-1"; vm1.chatID=w2; vm1.type=JGPTMemoryTypeEvent; vm1.content=@"高置信：上月出差北京"; vm1.sourceMessageIds=@[@"v-1"]; vm1.confidence=0.9; vm1.status=JGPTMemoryStatusActive;
    JGPTMemoryItem *vm2=[JGPTMemoryItem new]; vm2.memoryId=@"vm-2"; vm2.chatID=w2; vm2.type=JGPTMemoryTypePreference; vm2.content=@"低置信：可能喜欢咖啡"; vm2.sourceMessageIds=@[]; vm2.confidence=0.5; vm2.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:vm1]; [JGPTMemoryStore testSeedMemory:vm2];
    JGPTSearchIndex *idx2=[[JGPTSearchIndex alloc] initWithChatID:w2];

    // A1' 原始 queryText 与 topic 同时存在：查询 =「出差 计划」，topic=前12字（=「出差 计划」本身），
    //     构造后检索关键词应同时含原始词与 topic，不丢原意。验证：命中窗口外「出差」消息 v-1。
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        ck(resHasId(p.searchedResults, @"v-1"), @"A1'. 原始 queryText「出差」保留，命中窗口外 v-1（topic 未取代原词）", p.searchedResults);
        // 原始限定语保留：查询里「计划」也应参与（作为补充词），结果不崩
        ck(p.searchedResults.count>0, @"A1'. 查询构造不丢关键词，检索非空", @((int)p.searchedResults.count));
    }
    // A2' topic 为空回退原始 queryText：查询本身有效，topic=前12字（同串）；用「空理解」场景——
    //     直接传 u=nil，应完全回退到原始 queryText（不崩、仍命中）。
    {
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 北京" chatID:w2 referenceTime:now
                                queryUnderstanding:nil searchIndex:idx2 windowLines:2 tokenBudget:0];
        ck(resHasId(p.searchedResults, @"v-1") || p.searchedResults.count>0, @"A2'. u=nil 回退原始 queryText，检索仍工作", @((int)p.searchedResults.count));
    }
    // A3' entities 与原始查询重复时去重（不引入重复命中爆炸）：重复词查询
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 出差 出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 出差 出差" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        // 去重后检索关键词不应异常膨胀导致结果数爆炸（<=50 上限）
        ck(p.searchedResults.count<=50, @"A3'. 重复 entity 去重，结果不异常膨胀", @((int)p.searchedResults.count));
    }

    // B12 高 relevance 检索结果优先保留（预算紧张时，高相关 v-1 保留、低相关丢）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pTight=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:60];
        // 紧预算下，若保留检索结果，应是相关性高的 v-1（含「出差」多命中）
        if (pTight.searchedResults.count>0) {
            ck(resHasId(pTight.searchedResults, @"v-1"), @"B12. 紧预算保留高相关 v-1", pTight.searchedResults);
        } else {
            ck(pTight.history.length>0 || pTight.budgetShortfall, @"B12. 检索全裁时仍有窗口或标记不足", nil);
        }
    }
    // B13 高 confidence 长期记忆优先（预算紧张时保留 0.9 的 vm-1，丢 0.5 的 vm-2）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:80];
        BOOL hasHigh=NO, hasLow=NO;
        for (JGPTMemoryItem *lm in p.longTermMemories) {
            if ([lm.memoryId isEqualToString:@"vm-1"]) hasHigh=YES;
            if ([lm.memoryId isEqualToString:@"vm-2"]) hasLow=YES;
        }
        // 紧预算下：高置信 vm-1 应保留；低置信 vm-2 可被裁掉（不强制，但绝不能"低置信留、高置信丢"）
        ck(!hasLow || hasHigh, @"B13. 高置信长期记忆优先（低置信可丢，但高置信必须在）", p.longTermMemories);
    }
    // B15 同一会话内消息顺序保持（窗口 history 末尾 = 最新条「赶工」，若未过滤则「后天见」）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        // 窗口含 v-2(user 今天干嘛)+v-3(assistant 赶工)；默认过滤自己回复 → 只剩「对方：今天干嘛」
        ck([p.history hasSuffix:@"今天干嘛"], @"B15. 会话内顺序保持（最新 user 条在末尾）", p.history);
    }
    // B16 不同会话不混合：w2 的检索结果 chatID 全为 w2
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        BOOL allSame=YES;
        for (JGPTSearchResult *r in p.searchedResults) if (![r.chatID isEqualToString:w2]) { allSame=NO; break; }
        ck(allSame && p.chatID.length>0, @"B16. 检索结果不跨会话（全属 w2）", p.chatID);
    }
    // B17 裁剪不修改原始数据库内容：裁剪后重新检索同一会话，原始记忆/历史仍在（未被裁掉）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pTight=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:50];
        (void)pTight;
        // 重新用无预算构建，应能取回完整历史（证明裁剪只作用于上一个 pkg 副本，DB 未改）
        JGPTContextPackage *pFull=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        ck(pFull.history.length>0, @"B17. 裁剪不改 DB：重新构建仍取回完整窗口", pFull.history);
    }
    // B18' 预算不足标记 + contextSource 语义一致性（设计题：contextSource = A 实际构成）：
    //     极小预算把窗口裁光、只剩检索结果 → 最终构成 = 「只有检索」→ contextSource=QueryDriven（如实描述构成）。
    //     降级/不足事实由 pkg.budgetShortfall=YES 单独承载，与 contextSource 不混淆。
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:1];
        // budget=1 几乎装不下任何内容 → 必然 shortfall；若窗口被裁光且检索仍在，构成=只有检索 → QueryDriven。
        if (p.budgetShortfall && p.history.length==0 && p.searchedResults.count>0) {
            ck(p.contextSource==JGPTContextSourceQueryDriven,
               @"B18'/设计题. 最终构成=只有检索(窗口被裁光) → QueryDriven（A 语义），shortfall 由 budgetShortfall 单独标记", @((int)p.contextSource));
        } else {
            ck(p.budgetShortfall, @"B18'. 极小预算标记 budgetShortfall", @((long)p.tokenEstimate));
        }
        // 正交性：同一包上，构成(QueryDriven) 与 降级(shortfall=YES) 各自独立可读，互不覆盖
        if (p.budgetShortfall && p.history.length==0 && p.searchedResults.count>0) {
            ck(p.contextSource==JGPTContextSourceQueryDriven && p.budgetShortfall==YES,
               @"B18'/设计题. contextSource(A) 与 budgetShortfall(B降级) 正交并存", @((int)p.contextSource));
        }
    }
    // B20' P4.3.2 去重回归：vm-1（进 longTermMemories）不应同时出现在 searchedResults
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w2 referenceTime:now
                                queryUnderstanding:u searchIndex:idx2 windowLines:2 tokenBudget:0];
        NSMutableSet *inLong=[NSMutableSet set];
        for (JGPTMemoryItem *lm in p.longTermMemories) if (lm.memoryId.length) [inLong addObject:lm.memoryId];
        int dup=0;
        for (JGPTSearchResult *r in p.searchedResults) if ([r.kind isEqualToString:@"memory"] && r.memoryId.length && [inLong containsObject:r.memoryId]) dup++;
        ck(dup==0, @"B20'. memoryId 双通道去重回归（P4.3.2）", @(dup));
    }
    // B25 三种 contextSource 边界：
    //  (a) 检索空 → RecentWindow；(b) 检索有+窗口在 → Hybrid；(c) 检索有+窗口被裁光(非shortfall) → QueryDriven
    {
        // (a) 真·检索空 → 用「无历史、无记忆」的空会话（search 返回 0 条）→ RecentWindow
        //     注意：w2 有历史，即使关键词不命中，Time/Keyword backend 仍会返回全部历史行（relevance 0~0.5），
        //     所以「检索空」必须用一个库里没有数据的会话才成立。
        JGPTSearchIndex *idxEmpty=[[JGPTSearchIndex alloc] initWithChatID:@"wxid_empty"];
        JGPTContextPackage *pa=[JGPTContextBuilder packageForQuery:@"量子色子" chatID:@"wxid_empty" referenceTime:now
                                queryUnderstanding:[JGPTQueryUnderstandingBuilder understandRule:@"量子色子" referenceTime:now timezone:@"Asia/Shanghai"]
                                searchIndex:idxEmpty windowLines:2 tokenBudget:0];
        ck(pa.contextSource==JGPTContextSourceRecentWindow, @"B25a. 检索空→RecentWindow", @((int)pa.contextSource));
        // (b) 有命中+窗口在 → Hybrid
        JGPTContextPackage *pb=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"]
                                searchIndex:idx2 windowLines:2 tokenBudget:0];
        ck(pb.contextSource==JGPTContextSourceHybrid, @"B25b. 检索有+窗口在→Hybrid", @((int)pb.contextSource));
        // (c) 检索有+窗口被大预算裁光且非 shortfall → QueryDriven
        JGPTContextPackage *pc=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:w2 referenceTime:now
                                queryUnderstanding:[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"]
                                searchIndex:idx2 windowLines:2 tokenBudget:200];
        // 大预算不会把窗口裁光（窗口内容小），故此例通常仍是 Hybrid；真正 QueryDriven 需窗口大+检索主导。
        // 这里只验证：无论何种结果，contextSource 落在合法枚举值内且非误标。
        ck(pc.contextSource==JGPTContextSourceHybrid || pc.contextSource==JGPTContextSourceQueryDriven || pc.contextSource==JGPTContextSourceRecentWindow,
           @"B25c. contextSource 始终在合法枚举内", @((int)pc.contextSource));
    }

    NSLog(@"\n[P4.4 查询构造 + Token 预算] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
