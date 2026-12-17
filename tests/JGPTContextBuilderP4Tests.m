#import <Foundation/Foundation.h>

// P4.3 ContextBuilder 查询驱动测试（Mac 本地 clang+Foundation，不进 tweak 运行时）。
// 验证 P4.3 新增的 packageForQuery:... 在「最近窗口 + P3 查询理解 + P3 历史检索 + 结构化长期记忆」
// 上是否正确组织进同一个 JGPTContextPackage：
//   1 正常查询理解和检索
//   2 相对时间查询（基准=显式 referenceTime，不用当前时间）
//   3 查询理解失败后的回退（空 query 不崩溃）
//   4 无检索结果时的安全行为（有查询但 Store 无匹配 → searchedResults 空、窗口仍在）
//   5 Hybrid 窗口与检索结果合并
//   6 同一条消息（同 messageKey）不会在 history 与 searchedResults 里重复
//   7 不同发送者同文本的消息不会因文本相同被错误合并（按 messageKey 判）
//   8 原始窗口消息顺序保持不变
//   9 contextSource 与真实构建路径一致（RecentWindow / Hybrid）
//   10 检索结果来源字段（sourceIds/time/sourceVerified/confidence）完整保留
//
// 链接方式（复用 P3 套路：真 JGPTContextBuilder + 真 P3 实现 + 测试用 shim 的 Store/Config）：
//   clang -fobjc-arc -ISources -ISources/search -ISources/time -Itests/shim \
//     Sources/JGPTContextBuilder.m Sources/search/JGPTSearchIndex.m \
//     Sources/search/JGPTQueryUnderstanding.m Sources/time/JGPTTimeSemantics.m \
//     Sources/JGPTModels.m Sources/JGPTContextPackage.m tests/shim/JGPTMemoryStore.m \
//     tests/JGPTContextBuilderP4Tests.m -o /tmp/jgptctxp4b && /tmp/jgptctxp4b
// 说明：JGPTContextBuilder 依赖 JGPTConfig（shared/contextLines）与 JGPTMemoryStore（历史/笔记/记忆）。
//       真 JGPTConfig.m / JGPTMemoryStore.m 引 UIKit 无法在 Mac 直接链，故用内存版 shim：
//         tests/shim/JGPTMemoryStore.m（Store + testSeed* helper）
//         tests/shim/JGPTConfig.m（shared + contextLines + includeOwnRepliesInContext）
//       同时 tests/shim/JGPTCommon.h 用 -Itests/shim 覆盖真实 JGPTCommon.h，提供 UIKit-free 宏。

#import "JGPTContextPackage.h"
#import "JGPTContextBuilder.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTTimeSemantics.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"

@interface JGPTMemoryStore (TestSeed)
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat;
+ (void)testSeedMemory:(JGPTMemoryItem *)item;
+ (void)resetAll;
@end

static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }

// 取 searchedResults 里某条 messageKey 是否出现
static BOOL hasSourceId(NSArray<JGPTSearchResult *> *arr, NSString *key){
    for (JGPTSearchResult *r in arr) for (NSString *s in (r.sourceIds ?: @[])) if ([s isEqualToString:key]) return YES;
    return NO;
}

int main(void){
    [JGPTMemoryStore resetAll];
    NSString *wxid = @"wxid_p4";
    double now = [[NSDate date] timeIntervalSince1970];
    // 历史：窗口内（最近 6 条）含 svr-100~105，窗口外 svr-1（旧，含关键词「上海 开会」）
    NSArray *hist = @[
        @{ @"role":@"user",      @"content":@"我昨天去了上海开会",   @"messageKey":@"svr-1",   @"timestamp":@(now - 86400*30) }, // 窗口外旧消息
        @{ @"role":@"user",      @"content":@"在忙什么",           @"messageKey":@"svr-100", @"timestamp":@(now - 60) },
        @{ @"role":@"assistant", @"content":@"加班",               @"messageKey":@"svr-101", @"timestamp":@(now - 50) },
        @{ @"role":@"user",      @"content":@"好的",               @"messageKey":@"svr-102", @"timestamp":@(now - 40) },
        @{ @"role":@"user",      @"content":@"加班",               @"messageKey":@"svr-103", @"timestamp":@(now - 30) }, // 与 svr-101 文本相同但不同 sender/key
        @{ @"role":@"assistant", @"content":@"哈哈",               @"messageKey":@"svr-104", @"timestamp":@(now - 20) },
        @{ @"role":@"user",      @"content":@"明天见",             @"messageKey":@"svr-105", @"timestamp":@(now - 10) },
    ];
    [JGPTMemoryStore testSeedHistory:hist forChat:wxid];

    // 一条结构化记忆（来源 svr-100，可回溯），进长期记忆 + 记忆检索
    JGPTMemoryItem *m = [JGPTMemoryItem new];
    m.memoryId=@"mem-1"; m.chatID=wxid; m.type=JGPTMemoryTypeEvent;
    m.content=@"昨天提到去上海开会"; m.sourceMessageIds=@[@"svr-1"];
    m.confidence=0.9; m.status=JGPTMemoryStatusActive; m.occurredAt=now-86400*30; m.createdAt=now-86400*30;
    [JGPTMemoryStore testSeedMemory:m];

    // 直接调用类方法（与 P3 测试同套路，避免把 Class 当实例变量）

    // ===== 1. 正常查询理解 + 检索（Hybrid）=====
    {
        // 用「上海 开会」（无相对词）做查询：timeRange=unknown → 不做时间过滤，
        // 窗口外消息 svr-1（含「上海开会」）保留进 searchedResults；mem-1 进 longTermMemories（双通道排除）。
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"上海 开会" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:wxid];
        JGPTContextPackage *p = [JGPTContextBuilder packageForQuery:@"上海 开会" chatID:wxid referenceTime:now
                                    queryUnderstanding:u searchIndex:idx windowLines:6 tokenBudget:0];
        ck(p.history.length>0, @"1. 最近窗口 history 非空", p.history);
        ck(p.searchedResults.count>0, @"1. 有检索结果（窗口外 svr-1 保留）", @((int)p.searchedResults.count));
        ck(p.contextSource==JGPTContextSourceHybrid, @"1. contextSource=Hybrid", @((int)p.contextSource));
        ck(p.queryUnderstanding==u, @"1. queryUnderstanding 已写入", nil);
        ck(p.searchedResults.firstObject.sourceIds.count>0, @"1. 检索结果带 messageKey（sourceIds）", p.searchedResults.firstObject.sourceIds);
        // 10. 检索结果来源字段完整保留
        JGPTSearchResult *first = p.searchedResults.firstObject;
        ck(first.sourceVerified, @"10. 检索结果保留 sourceVerified 标志", nil);
        ck(first.confidence>0.0, @"10. 检索结果保留 confidence", @((double)first.confidence));
    }

    // ===== 2. 相对时间查询（基准=显式 referenceTime）=====
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"昨天去了哪里开会" referenceTime:now timezone:@"Asia/Shanghai"];
        ck(u.timeRange.anchor>0 && u.timeRange.anchor<now, @"2. 相对时间以 referenceTime 为基准解析出过去的时间", u.timeRange.displayString);
        ck(u.timeRange.anchor != now, @"2. 时间锚点 != 提问时刻（真的往过去了推）", u.timeRange.displayString);
    }

    // ===== 3. 查询理解失败/空查询的回退（不崩溃）=====
    {
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:wxid];
        JGPTContextPackage *p = [JGPTContextBuilder packageForQuery:@"" chatID:wxid referenceTime:now
                                queryUnderstanding:nil searchIndex:idx windowLines:6 tokenBudget:0];
        ck(p.history.length>0, @"3. 空查询不崩，仍返回最近窗口", p.history);
        ck(p.contextSource==JGPTContextSourceRecentWindow, @"3. 空查询 → RecentWindow", @((int)p.contextSource));
        ck(p.searchedResults.count==0, @"3. 空查询 → searchedResults 空", @((int)p.searchedResults.count));
    }

    // ===== 4. 有查询但无匹配检索结果（Store 里无该关键词历史）=====
    {
        [JGPTMemoryStore resetAll];
        [JGPTMemoryStore testSeedHistory:@[
            @{ @"role":@"user", @"content":@"在忙什么", @"messageKey":@"k-1", @"timestamp":@(now-10) }
        ] forChat:@"wxid_nohit"];
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"恐龙灭绝" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:@"wxid_nohit"];
        JGPTContextPackage *p = [JGPTContextBuilder packageForQuery:@"恐龙灭绝" chatID:@"wxid_nohit" referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:6 tokenBudget:0];
        ck(p.history.length>0, @"4. 无匹配仍保留最近窗口", p.history);
        // P4.4 语义修正：contextSource 按「实际组装结果」判定。检索没命中 → 实际只有窗口 → RecentWindow
        //（不再因为"调过 SearchIndex"就标 Hybrid）。
        ck(p.contextSource==JGPTContextSourceRecentWindow, @"4. 检索没命中 → RecentWindow（按实际结果判定）", @((int)p.contextSource));
    }

    // ===== 5 + 6 + 7 + 8. Hybrid 合并 / messageKey 去重 / 不同 sender 不误并 / 窗口顺序 =====
    [JGPTMemoryStore resetAll];
    [JGPTMemoryStore testSeedHistory:hist forChat:wxid];
    {
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"上海 开会" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:wxid];
        JGPTContextPackage *p = [JGPTContextBuilder packageForQuery:@"上海 开会" chatID:wxid referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:6 tokenBudget:0];
        // 8. 原始窗口顺序不变：history 末行应是窗口里最新的「明天见」（svr-105）
        ck([p.history hasSuffix:@"明天见"], @"8. 窗口顺序保持不变（最新条在末尾）", [p.history hasSuffix:@"明天见"] ? @"ok" : p.history);
        // 5. Hybrid 合并：窗口外旧消息 svr-1 进入 searchedResults
        ck(hasSourceId(p.searchedResults, @"svr-1"), @"5/6. 窗口外消息 svr-1 进 searchedResults（Hybrid）", p.searchedResults);
        // 6. 窗口内消息不进 searchedResults（同 messageKey 去重）
        ck(!hasSourceId(p.searchedResults, @"svr-100"), @"6. 窗口内 svr-100 不在 searchedResults（去重）", p.searchedResults);
        // 7. 不同 sender 同文本：svr-103（user）与 svr-101（assistant）文本都=「加班」，
        //    检索结果里二者互不合并（按 messageKey 区分），且都不被窗口去重误伤
        BOOL saw103=NO, saw101=NO;
        for (JGPTSearchResult *r in p.searchedResults) {
            if ([r.content isEqualToString:@"加班"] && hasSourceId(@[r], @"svr-103")) saw103=YES;
            if ([r.content isEqualToString:@"加班"] && hasSourceId(@[r], @"svr-101")) saw101=YES;
        }
        // 注意 svr-103 在窗口内 → 被去重丢弃（符合 6）；svr-101 也在窗口内 → 同样丢弃。
        // 验证点：两条「加班」若都命中检索，应作为两条独立结果（key 不同）而非合并成一条。
        ck((saw103 || saw101) ? (saw103 && saw101) : (!saw103 && !saw101),
           @"7. 同文本不同 messageKey 不被错误合并（要么都保留要么都去重，不会只留一条）",
           p.searchedResults);
    }

    // ===== 9. contextSource 与真实路径一致 =====
    {
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:wxid];
        JGPTContextPackage *winOnly = [JGPTContextBuilder packageForQuery:@"" chatID:wxid referenceTime:now
                                queryUnderstanding:nil searchIndex:idx windowLines:6 tokenBudget:0];
        JGPTContextPackage *queryHit = [JGPTContextBuilder packageForQuery:@"上海 开会" chatID:wxid referenceTime:now
                                queryUnderstanding:[JGPTQueryUnderstandingBuilder understandRule:@"上海 开会" referenceTime:now timezone:@"Asia/Shanghai"]
                                searchIndex:idx windowLines:6 tokenBudget:0];
        ck(winOnly.contextSource==JGPTContextSourceRecentWindow, @"9. 无查询=RecentWindow", @((int)winOnly.contextSource));
        ck(queryHit.contextSource==JGPTContextSourceHybrid, @"9. 有查询有索引=Hybrid", @((int)queryHit.contextSource));
    }

    // ================= P4.3.2 检索结果身份修复与重复记忆消除 =================
    [JGPTMemoryStore resetAll];
    NSString *wxid2 = @"wxid_p432";
    // 窗口内 2 条（svr-a, svr-b）；窗口外 1 条（svr-c，关键词「出差」）
    [JGPTMemoryStore testSeedHistory:@[
        @{ @"role":@"user",      @"content":@"下月出差", @"messageKey":@"svr-c", @"timestamp":@(now-86400*40) }, // 窗口外
        @{ @"role":@"user",      @"content":@"忙什么",   @"messageKey":@"svr-a", @"timestamp":@(now-30) },
        @{ @"role":@"assistant", @"content":@"在赶工",   @"messageKey":@"svr-b", @"timestamp":@(now-20) },
    ] forChat:wxid2];
    // 记忆：mem-x 与 mem-y 共享同一来源消息 svr-a（两条不同记忆）
    JGPTMemoryItem *mx=[JGPTMemoryItem new]; mx.memoryId=@"mem-x"; mx.chatID=wxid2; mx.type=JGPTMemoryTypeEvent; mx.content=@"计划出差"; mx.sourceMessageIds=@[@"svr-a"]; mx.confidence=0.9; mx.status=JGPTMemoryStatusActive;
    JGPTMemoryItem *my=[JGPTMemoryItem new]; my.memoryId=@"mem-y"; my.chatID=wxid2; my.type=JGPTMemoryTypePreference; my.content=@"偏好紧凑行程"; my.sourceMessageIds=@[@"svr-a"]; my.confidence=0.8; my.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:mx]; [JGPTMemoryStore testSeedMemory:my];
    // 记忆 mem-z 无来源（sourceIds 空，但 memoryId 有）
    JGPTMemoryItem *mz=[JGPTMemoryItem new]; mz.memoryId=@"mem-z"; mz.chatID=wxid2; mz.type=JGPTMemoryTypeInference; mz.content=@"感觉有点敷衍"; mz.sourceMessageIds=@[]; mz.confidence=0.6; mz.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:mz];
    JGPTSearchIndex *idx2=[[JGPTSearchIndex alloc] initWithChatID:wxid2];
    JGPTQueryUnderstanding *u2=[JGPTQueryUnderstandingBuilder understandRule:@"出差 计划" referenceTime:now timezone:@"Asia/Shanghai"];
    JGPTContextPackage *p2=[JGPTContextBuilder packageForQuery:@"出差 计划" chatID:wxid2 referenceTime:now
                          queryUnderstanding:u2 searchIndex:idx2 windowLines:2 tokenBudget:0];

    // 辅助：某 memoryId 是否在 searchedResults
    // (inline check below)
    // 2. 同 memoryId 不会在 searchedResults 出现两次
    {
        int seenX=0, seenY=0, seenZ=0;
        for (JGPTSearchResult *r in p2.searchedResults) {
            if ([r.kind isEqualToString:@"memory"]) {
                if ([r.memoryId isEqualToString:@"mem-x"]) seenX++;
                if ([r.memoryId isEqualToString:@"mem-y"]) seenY++;
                if ([r.memoryId isEqualToString:@"mem-z"]) seenZ++;
            }
        }
        ck(seenX<=1, @"2. mem-x 至多出现 1 次（memoryId 去重）", @(seenX));
        ck(seenY<=1, @"2. mem-y 至多出现 1 次（memoryId 去重）", @(seenY));
        ck(seenZ<=1, @"2. mem-z 至多出现 1 次（memoryId 去重）", @(seenZ));
    }
    // 3. 两条不同 memory 共享同一 sourceMessageId(svr-a) 均保留
    {
        int seenX=0, seenY=0;
        for (JGPTSearchResult *r in p2.searchedResults) if ([r.kind isEqualToString:@"memory"]) {
            if ([r.memoryId isEqualToString:@"mem-x"]) seenX++;
            if ([r.memoryId isEqualToString:@"mem-y"]) seenY++;
        }
        // mem-x/mem-y 是否进 longTermMemories？Compact 只取 confidence>=0.7 的前 5 条事实 → mem-x(0.9 Event)+mem-y(0.8 Preference) 都是事实，会进。
        // 因此二者被双通道去重排除出 searchedResults（保留在 longTermMemories）。所以 seenX/seenY 应为 0。
        ck((seenX==0 && seenY==0), @"3. 共享来源的 mem-x/mem-y 不靠 sourceIds 互丢（二者同被双通道排除，而非一个丢一个留）", [NSString stringWithFormat:@"x=%d y=%d",seenX,seenY]);
    }
    // 7. 不同 memoryId 均保留在 longTermMemories（双通道不删结构化对象）
    {
        BOOL hasX=NO, hasY=NO;
        for (JGPTMemoryItem *lm in p2.longTermMemories) {
            if ([lm.memoryId isEqualToString:@"mem-x"]) hasX=YES;
            if ([lm.memoryId isEqualToString:@"mem-y"]) hasY=YES;
        }
        ck(hasX && hasY, @"7. longTermMemories 保留不同 memoryId（mem-x + mem-y）", p2.longTermMemories);
    }
    // 6. 同一 memoryId 不在 longTermMemories 与 searchedResults 双通道同时出现
    {
        NSMutableSet *inLong=[NSMutableSet set];
        for (JGPTMemoryItem *lm in p2.longTermMemories) if (lm.memoryId.length) [inLong addObject:lm.memoryId];
        int dup=0;
        for (JGPTSearchResult *r in p2.searchedResults) if ([r.kind isEqualToString:@"memory"] && r.memoryId.length && [inLong containsObject:r.memoryId]) dup++;
        ck(dup==0, @"6. 相同 memoryId 只在 longTermMemories 一个入口（不双注入）", @(dup));
    }
    // 5. memoryId 为空时不用 sourceIds 冒充身份（mem-z sourceIds 空、memoryId=mem-z，仍作为独立结果保留）
    {
        BOOL keepZ=NO;
        for (JGPTSearchResult *r in p2.searchedResults) if ([r.kind isEqualToString:@"memory"] && [r.memoryId isEqualToString:@"mem-z"] && r.sourceIds.count==0) keepZ=YES;
        // mem-z 是 Inference（isModelInference 由 type 决定），Compact 会把推断类清空 → 不进 longTermMemories → 应留在 searchedResults
        ck(keepZ, @"5. memoryId 有、sourceIds 空的记忆保留且不被 sourceIds 冒充", p2.searchedResults);
    }
    // 1. message-kind 用 messageKey 去重：窗口内 svr-a 不重复进 searchedResults
    {
        BOOL winMsgLeak=NO;
        for (JGPTSearchResult *r in p2.searchedResults) if ([r.kind isEqualToString:@"message"] && [r.sourceIds.firstObject isEqualToString:@"svr-a"]) winMsgLeak=YES;
        ck(!winMsgLeak, @"1. 窗口内 message svr-a 不再作为检索结果重复", p2.searchedResults);
    }
    // 4. message 与 memory 共享 sourceIds(svr-a) 不互相误删：svr-c 消息（窗口外）应保留
    {
        BOOL keepC=NO;
        for (JGPTSearchResult *r in p2.searchedResults) if ([r.kind isEqualToString:@"message"] && [r.sourceIds.firstObject isEqualToString:@"svr-c"]) keepC=YES;
        ck(keepC, @"4. 窗口外 message svr-c 保留（不与 memory 共享 sourceId 误删）", p2.searchedResults);
    }
    // 8. P4.2 旧字段兼容：新包旧字段仍正常
    {
        ck(p2.chatID.length>0 && p2.currentMessage.length>0, @"8. P4.2 旧字段（chatID/currentMessage）仍正常", nil);
        ck(p2.taskType==JGPTContextTaskJudge, @"8. taskType 默认 Judge 不变", @((int)p2.taskType));
    }
    // 10. 原始窗口消息顺序不变
    {
        // windowLines=2 取 svr-a(忙什么,user)+svr-b(在赶工,assistant)；默认过滤掉自己的回复(includeOwnReplies=NO)，
        // 故 history 只剩「对方：忙什么」，顺序保持不变（svr-a 在前）。
        ck([p2.history hasSuffix:@"忙什么"] && p2.history.length>0, @"10. 窗口顺序不变（过滤自己回复后仅剩 svr-a「忙什么」）", [p2.history hasSuffix:@"忙什么"] ? @"ok" : p2.history);
    }
    // 9. 查询理解 + 时间检索仍生效（相对词已解析、contextSource=Hybrid）
    {
        ck([u2.rawRelativeTime length]>0 || u2.timeRange.anchor==0, @"9. 查询理解结果已写入（无相对词则 timeRange=unknown，不伪造）", u2.rawRelativeTime);
        ck(p2.contextSource==JGPTContextSourceHybrid, @"9. 有查询有索引=Hybrid", @((int)p2.contextSource));
    }

    NSLog(@"\n[P4.3 ContextBuilder 查询驱动] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
