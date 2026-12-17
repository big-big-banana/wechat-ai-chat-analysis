#import <Foundation/Foundation.h>

// P4.5 补充修正测试（时间锚点安全性 + regenerate Full 记忆语义）。
// 验证「实际输出」：
//  A. referenceTime 缺失/无效时，查询理解的时间范围 = unknown（anchor 0），绝不用当前时间兜底；
//     有效 timestamp 时正常解析相对时间；0 不会被转成当前时间。
//  B. regenerate（Full 模式）：仍走统一引擎（检索 + 去重 + 预算），保留全量长期记忆（事实+推断），
//     同一 memoryId 不重复注入，原始任务消息/会话不变；手动/自动仍用 Compact（策略不变）。
//
// 跑法（referenceTimeForChat 在 Engine 里、依赖 UIKit，无法直接链；这里测「Builder 透传 0 → P3 unknown」
//      这一可观测效果 + Full 变体的实际输出）：
//   clang -fobjc-arc -ISources -ISources/search -ISources/time -Itests/shim \
//     Sources/JGPTContextBuilder.m Sources/search/JGPTSearchIndex.m \
//     Sources/search/JGPTQueryUnderstanding.m Sources/time/JGPTTimeSemantics.m \
//     Sources/JGPTModels.m Sources/JGPTContextPackage.m Sources/JGPTPrompts.m \
//     tests/shim/JGPTMemoryStore.m tests/shim/JGPTConfig.m \
//     tests/JGPTContextSupplementP45bTests.m -o /tmp/jgptp45b && /tmp/jgptp45b

#import "JGPTContextPackage.h"
#import "JGPTContextBuilder.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTTimeSemantics.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"
#import "JGPTModels.h"
#import "JGPTPrompts.h"

@interface JGPTMemoryStore (TestSeedP45b)
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat;
+ (void)testSeedMemory:(JGPTMemoryItem *)item;
+ (void)resetAll;
@end

static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }

int main(void){
    [JGPTMemoryStore resetAll];
    double now=[[NSDate date] timeIntervalSince1970];
    NSString *w=@"wxid_sup";
    // 1 条窗口内 + 窗口外 1 条（关键词「出差」）+ 2 条长期记忆（事实 0.9 + 推断 0.6）
    [JGPTMemoryStore testSeedHistory:@[
        @{ @"role":@"user", @"content":@"我下月出差北京", @"messageKey":@"s-0", @"timestamp":@(now-86400*12) }, // 窗口外
        @{ @"role":@"user", @"content":@"上季度也出差过上海", @"messageKey":@"s-9", @"timestamp":@(now-86400*90) }, // 窗口外旧消息，关键词「出差」，不与任何记忆绑定（保证 B2 检索有保留结果）
        @{ @"role":@"user", @"content":@"最近忙吗",         @"messageKey":@"s-1", @"timestamp":@(now-20) },
    ] forChat:w];
    JGPTMemoryItem *mf=[JGPTMemoryItem new]; mf.memoryId=@"sf-1"; mf.chatID=w; mf.type=JGPTMemoryTypeEvent; mf.content=@"下月计划出差北京"; mf.sourceMessageIds=@[@"s-0"]; mf.confidence=0.9; mf.status=JGPTMemoryStatusActive;
    JGPTMemoryItem *mi=[JGPTMemoryItem new]; mi.memoryId=@"si-1"; mi.chatID=w; mi.type=JGPTMemoryTypeInference; mi.content=@"感觉 ta 有点敷衍"; mi.sourceMessageIds=@[]; mi.confidence=0.6; mi.isModelInference=YES; mi.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:mf]; [JGPTMemoryStore testSeedMemory:mi];
    JGPTSearchIndex *idx=[[JGPTSearchIndex alloc] initWithChatID:w];

    // ===== A. referenceTime 安全性 =====
    // A1 有效 timestamp：相对词「昨天」以该时间戳为基准解析出过去时间
    {
        double ts=now-86400; // 可信发送时间
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"昨天聊了什么" referenceTime:ts timezone:@"Asia/Shanghai"];
        ck(u.timeRange.anchor>0 && u.timeRange.anchor<ts, @"A1. 有效 timestamp → 相对时间正常解析", u.timeRange.displayString);
    }
    // A2 timestamp 缺失（referenceTime=0）：relative 词 → timeRange = unknown（anchor 0），不转当前时间
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"昨天聊了什么" referenceTime:0 timezone:@"Asia/Shanghai"];
        ck(u.timeRange.anchor==0 && u.timeRange.precision==JGPTTimePrecisionUnknown, @"A2. referenceTime=0 → unknown（不当前时间兜底）", u.timeRange.displayString);
    }
    // A3 通过 packageForQuery 透传 0：理解层 timeRange 保持 unknown，不因 0 被换成 now
    {
        // 用便捷版（内部自建理解+索引），ref=0 应透传 → 理解层 timeRange=unknown
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"昨天聊了什么" chatID:w referenceTime:0 windowLines:2 tokenBudget:0];
        ck(p.queryUnderstanding && p.queryUnderstanding.timeRange.anchor==0,
           @"A3. 便捷 packageForQuery 透传 0 → 理解层 unknown（不当前时间兜底）",
           p.queryUnderstanding ? p.queryUnderstanding.timeRange.displayString : @"(理解层 nil)");
    }
    // A4 无效值（负数 / 非有限）等同 unknown：负数按 <=0 处理 → unknown
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"昨天" referenceTime:-12345 timezone:@"Asia/Shanghai"];
        ck(u.timeRange.anchor==0, @"A4. 无效(负)referenceTime → unknown", u.timeRange.displayString);
    }
    // A5 messageKey 查不到（空 key）→ referenceTime 应为 0（unknown），此处验证 Builder 对 0 的处理不崩且 timeRange unknown
    {
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"前天去了哪" chatID:@"wxid_no_hist" referenceTime:0
                                queryUnderstanding:nil searchIndex:[[JGPTSearchIndex alloc] initWithChatID:@"wxid_no_hist"]
                                windowLines:2 tokenBudget:0];
        ck(p.queryUnderstanding.timeRange.anchor==0, @"A5. 查不到记录(0) → unknown，检索不触发相对时间", p.queryUnderstanding.timeRange.displayString);
    }

    // ===== B. regenerate Full 记忆语义 =====
    // B1 Full 模式：longTermMemories(事实) 与 longTermInferences(推断) 都保留
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        BOOL hasFact=NO, hasInf=NO;
        for (JGPTMemoryItem *lm in p.longTermMemories) if ([lm.memoryId isEqualToString:@"sf-1"]) hasFact=YES;
        for (JGPTMemoryItem *li in p.longTermInferences) if ([li.memoryId isEqualToString:@"si-1"]) hasInf=YES;
        ck(hasFact && hasInf, @"B1. Full 保留事实+推断长期记忆", [NSString stringWithFormat:@"fact=%d inf=%d",(int)hasFact,(int)hasInf]);
    }
    // B2 regenerate 仍执行查询驱动检索（searchedResults 非空）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        // windowLines=1 → 窗口只含最新 1 条（s-1）；s-0/s-9 都在窗口外，其「出差」消息结果不被去重 → 保留
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:1 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        ck(p.searchedResults.count>0, @"B2. Full regenerate 仍做检索", @((int)p.searchedResults.count));
    }
    // B3 Full 仍遵守预算（正预算使估算受控或标记 shortfall）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pFull0=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        JGPTContextPackage *pTight=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:40
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        ck((pTight.tokenEstimate<=40 && pTight.budgetShortfall==NO)
           || (pTight.tokenEstimate>40 && pTight.budgetShortfall==YES),
           @"B3. Full 仍遵守预算（受控或如实标记 shortfall）",
           [NSString stringWithFormat:@"tight=%ld full0=%ld sf=%d",(long)pTight.tokenEstimate,(long)pFull0.tokenEstimate,(int)pTight.budgetShortfall]);
    }
    // B4 同一 memoryId 不重复注入：Full 的推断记忆 si-1 在 longTermInferences 里，则不应再进 searchedResults(memory)
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"敷衍" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"敷衍" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        int dup=0;
        for (JGPTMemoryItem *li in p.longTermInferences) {
            if (li.memoryId.length) {
                for (JGPTSearchResult *r in p.searchedResults) if ([r.kind isEqualToString:@"memory"] && [r.memoryId isEqualToString:li.memoryId]) dup++;
            }
        }
        for (JGPTMemoryItem *lm in p.longTermMemories) {
            if (lm.memoryId.length) {
                for (JGPTSearchResult *r in p.searchedResults) if ([r.kind isEqualToString:@"memory"] && [r.memoryId isEqualToString:lm.memoryId]) dup++;
            }
        }
        ck(dup==0, @"B4. Full 记忆与检索记忆按 memoryId 双通道去重（不重注）", @(dup));
    }
    // B5 原始任务消息 + 会话不变：regenerate 用 sourceText 查、chatID 固定
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeFull];
        ck([p.currentMessage isEqualToString:@"出差"] && [p.chatID isEqualToString:w], @"B5. 原始任务消息/会话不变", p.chatID);
    }
    // B6 手动/自动仍用 Compact（策略不变）：Compact 下推断类被清空、事实只取高置信前几条
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"出差" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pC=[JGPTContextBuilder packageForQuery:@"出差" chatID:w referenceTime:now
                                queryUnderstanding:u searchIndex:idx windowLines:2 tokenBudget:0
                                longTermMemoryMode:JGPTLongTermMemoryModeCompact];
        ck(pC.longTermInferences.count==0, @"B6. Compact（手动/自动默认）清空推断类（既有策略不变）", @((int)pC.longTermInferences.count));
    }

    NSLog(@"\n[P4.5 补充修正：时间锚点 + Full 语义] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
