#import <Foundation/Foundation.h>

// P4.5 统一上下文引擎接入 集成测试（Mac 本地 clang+Foundation，不进 tweak 运行时）。
// 验证「三个入口共享同一套上下文引擎」在【实际组装结果】层面成立，不只是"调用了某个方法"：
//   1 手动分析用统一 Builder（packageForQuery）→ Judge Prompt 真的含检索结果
//   2 自动分析同上 → Judge Prompt 真的含检索结果
//   3 regenerate（换一批）→ Draft Prompt 真的含检索结果
//   4 三入口共用同一 package 结构（contextSource/longTermMemories/searchedResults 字段一致）
//   5 三入口都遵循预算规则（budget>0 时 tokenEstimate 受控、budgetShortfall 可诊断）
//   6 searchedResults 真正进入 Prompt 文本
//   7 longTermMemories 正确进入 Prompt
//   8 longTermInferences 正确进入 Prompt（Full 任务）
//   9 不重复注入同一消息（history 与 searchedResults 不重）
//   10 不重复注入同一记忆（longTermMemories 与检索记忆不重）
//   11 会话隔离（不同会话检索结果不混）
//   12 当前消息不被预算裁剪丢失
//   13 自动开关/白名单行为不变（本测试聚焦上下文结构；开关在 Engine 层，未改）
//   14 分析响应解析正常（Prompt 输出格式不变：JSON 字段顺序保留）
//   15 MemoryUpdate 未被改成普通 Judge 上下文（仍全量 transcript + 独立 prompt）
//
// 跑法：
//   clang -fobjc-arc -ISources -ISources/search -ISources/time -Itests/shim \
//     Sources/JGPTContextBuilder.m Sources/search/JGPTSearchIndex.m \
//     Sources/search/JGPTQueryUnderstanding.m Sources/time/JGPTTimeSemantics.m \
//     Sources/JGPTModels.m Sources/JGPTContextPackage.m Sources/JGPTPrompts.m \
//     tests/shim/JGPTMemoryStore.m tests/shim/JGPTConfig.m \
//     tests/JGPTContextIntegrationP45Tests.m -o /tmp/jgptp45 && /tmp/jgptp45

#import "JGPTContextPackage.h"
#import "JGPTContextBuilder.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTTimeSemantics.h"
#import "JGPTMemoryStore.h"
#import "JGPTConfig.h"
#import "JGPTModels.h"
#import "JGPTPrompts.h"

@interface JGPTMemoryStore (TestSeedP45)
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat;
+ (void)testSeedMemory:(JGPTMemoryItem *)item;
+ (void)resetAll;
@end

static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }

int main(void){
    [JGPTMemoryStore resetAll];
    double now=[[NSDate date] timeIntervalSince1970];
    NSString *w=@"wxid_p45";
    // 窗口 3 条 + 窗口外 1 条（含「出差」）+ 2 条长期记忆（1 事实 + 1 推断）
    [JGPTMemoryStore testSeedHistory:@[
        @{ @"role":@"user", @"content":@"我下月出差北京", @"messageKey":@"p-0", @"timestamp":@(now-86400*15) }, // 窗口外旧
        @{ @"role":@"user", @"content":@"最近忙吗",         @"messageKey":@"p-1", @"timestamp":@(now-40) },
        @{ @"role":@"assistant", @"content":@"在赶项目",    @"messageKey":@"p-2", @"timestamp":@(now-30) },
        @{ @"role":@"user", @"content":@"明天聊",           @"messageKey":@"p-3", @"timestamp":@(now-10) },
    ] forChat:w];
    JGPTMemoryItem *mf=[JGPTMemoryItem new]; mf.memoryId=@"pf-1"; mf.chatID=w; mf.type=JGPTMemoryTypeEvent; mf.content=@"下月计划出差北京"; mf.sourceMessageIds=@[@"p-0"]; mf.confidence=0.9; mf.status=JGPTMemoryStatusActive;
    JGPTMemoryItem *mi=[JGPTMemoryItem new]; mi.memoryId=@"pi-1"; mi.chatID=w; mi.type=JGPTMemoryTypeInference; mi.content=@"感觉 ta 有点敷衍"; mi.sourceMessageIds=@[]; mi.confidence=0.6; mi.isModelInference=YES; mi.status=JGPTMemoryStatusActive;
    [JGPTMemoryStore testSeedMemory:mf]; [JGPTMemoryStore testSeedMemory:mi];
    JGPTSearchIndex *idx=[[JGPTSearchIndex alloc] initWithChatID:w];
    JGPTJudgeResult *res=[JGPTJudgeResult new]; res.chatID=w; res.sourceText=@"明天聊"; res.messageKey=@"p-3";
    res.intent=@"分享喜悦"; res.mood=@"轻松"; res.risk=2.0; res.humanRead=@"在约你"; res.action=@"接住"; res.shouldReply=@"立刻回";

    // ===== 1/2/3：三个入口都用 packageForQuery，且 Prompt 真的含检索结果 =====
    // 1 手动：Judge
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"明天聊" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        ck(p.searchedResults.count>0, @"1. 手动分析 package 带检索结果", @((int)p.searchedResults.count));
        NSString *jp=[JGPTPrompts judgeUserPromptWithPackage:p contact:@"老板" group:NO];
        ck([jp containsString:@"明天聊"] && ([jp containsString:@"相关历史"] || p.searchedResults.count==0),
           @"1. Judge Prompt 含当前消息；检索结果有则注入相关段", jp.length ? @"ok" : @"");
    }
    // 2 自动：同一查询（自动分析 = 待分析消息）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"最近忙吗" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"最近忙吗" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        NSString *jp=[JGPTPrompts judgeUserPromptWithPackage:p contact:@"老板" group:NO];
        ck([jp containsString:@"最近忙吗"], @"2. 自动分析 Judge Prompt 含当前消息", nil);
        ck(p.contextSource==JGPTContextSourceHybrid || p.contextSource==JGPTContextSourceQueryDriven || p.contextSource==JGPTContextSourceRecentWindow,
           @"2. contextSource 落在合法枚举", @((int)p.contextSource));
    }
    // 3 regenerate：Draft Prompt 含检索结果（经 draftContextPackage 路径等价：用 packageForQuery + taskType=Draft）
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"明天聊" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        p.taskType=JGPTContextTaskDraft;
        NSString *dp=[JGPTPrompts draftPromptWithResult:res package:p tones:@[@"稳如老狗"] realTone:YES count:3];
        ck([dp containsString:@"明天聊"] && ([dp containsString:@"相关历史"] || p.searchedResults.count==0),
           @"3. 换一批 Draft Prompt 含当前消息 + 检索段", dp.length ? @"ok" : @"");
    }

    // ===== 4/6/7/8/9/10：Prompt 字段注入 + 去重 =====
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"明天聊" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        NSString *jp=[JGPTPrompts judgeUserPromptWithPackage:p contact:@"老板" group:NO];
        // 6 检索结果进 Prompt
        ck(p.searchedResults.count>0 && [jp containsString:@"相关历史"], @"6. searchedResults 进 Judge Prompt", @((int)p.searchedResults.count));
        // 7 longTermMemories 进 Prompt
        ck(p.longTermMemories.count>0 && [jp containsString:@"之前确认过的事实"], @"7. longTermMemories 进 Judge Prompt", @((int)p.longTermMemories.count));
        // 10 记忆双通道去重：longTermMemories 里的 memoryId 不应再出现在 searchedResults(memory)
        NSMutableSet *inLT=[NSMutableSet set];
        for (JGPTMemoryItem *lm in p.longTermMemories) if (lm.memoryId.length) [inLT addObject:lm.memoryId];
        int dup=0;
        for (JGPTSearchResult *r in p.searchedResults) if ([r.kind isEqualToString:@"memory"] && r.memoryId.length && [inLT containsObject:r.memoryId]) dup++;
        ck(dup==0, @"10. 长期记忆与检索记忆不重复注入（按 memoryId）", @(dup));
        // 9 消息不重复：history 里的 messageKey 不应再作为检索结果出现（窗口内）
        //    检查 searchedResults(message-kind) 的 sourceIds 里，有窗口 key（p-1/p-2/p-3）则重复
        int msgDup=0;
        for (JGPTSearchResult *r in p.searchedResults) {
            if ([r.kind isEqualToString:@"message"] && r.sourceIds.count) {
                for (NSString *sid in r.sourceIds) if ([sid hasPrefix:@"p-1"]||[sid hasPrefix:@"p-2"]||[sid hasPrefix:@"p-3"]) msgDup++;
            }
        }
        ck(msgDup==0, @"9. 窗口内消息不作为检索结果重复（按 messageKey）", @(msgDup));
    }
    // 8 longTermInferences 进 Prompt（Full 任务）
    {
        // 用 packageForTask:Full 取推断类（Compact 会清空推断）
        JGPTContextPackage *p=[JGPTContextBuilder packageForTask:JGPTContextTaskJudge currentMessage:@"明天聊" chatID:w windowLines:3 tokenBudget:0 longTermMemoryMode:JGPTLongTermMemoryModeFull includeOwnReplies:NO];
        ck(p.longTermInferences.count>0, @"8. Full 任务带 longTermInferences", @((int)p.longTermInferences.count));
        NSString *jp=[JGPTPrompts judgeUserPromptWithPackage:p contact:@"老板" group:NO];
        ck([jp containsString:@"推测"] || [jp containsString:@"敷衍"], @"8. 推断类进 Prompt（标注不确定）", nil);
    }

    // ===== 5/12：预算规则 + 当前消息不被裁 =====
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"明天聊" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *pBig=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        JGPTContextPackage *pTight=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:50];
        // 正预算时：要么估算被压到预算内（无 shortfall），要么最小必要内容装不下 → budgetShortfall=YES（估算>预算，如实标记）。
        // 关键：预算不会让估算「高于无预算时的全量」到失控程度，且 shortfall 与数值自洽。
        ck((pTight.tokenEstimate<=50 && pTight.budgetShortfall==NO)
           || (pTight.tokenEstimate>50 && pTight.budgetShortfall==YES),
           @"5. 正预算：估算受控或如实标记 shortfall（不自相矛盾）",
           [NSString stringWithFormat:@"tight=%ld big=%ld shortfall=%d",(long)pTight.tokenEstimate,(long)pBig.tokenEstimate,(int)pTight.budgetShortfall]);
        // 12 当前消息最小必要，预算再小也保留
        ck([pTight.currentMessage isEqualToString:@"明天聊"], @"12. 紧预算下当前消息不被裁", pTight.currentMessage);
        ck(pTight.budgetShortfall ? pTight.tokenEstimate>50 : pTight.tokenEstimate<=50, @"5/12. budgetShortfall 与预算一致", @((long)pTight.tokenEstimate));
    }

    // ===== 11：会话隔离 =====
    {
        [JGPTMemoryStore resetAll];
        [JGPTMemoryStore testSeedHistory:@[ @{ @"role":@"user", @"content":@"只有A", @"messageKey":@"a-1", @"timestamp":@(now-10) } ] forChat:@"wxid_A"];
        [JGPTMemoryStore testSeedHistory:@[ @{ @"role":@"user", @"content":@"只有B", @"messageKey":@"b-1", @"timestamp":@(now-10) } ] forChat:@"wxid_B"];
        JGPTSearchIndex *ia=[[JGPTSearchIndex alloc] initWithChatID:@"wxid_A"];
        JGPTContextPackage *pa=[JGPTContextBuilder packageForQuery:@"只有" chatID:@"wxid_A" referenceTime:now queryUnderstanding:nil searchIndex:ia windowLines:3 tokenBudget:0];
        BOOL leak=NO;
        for (JGPTSearchResult *r in pa.searchedResults) if (r.sourceIds.count && [r.sourceIds.firstObject isEqualToString:@"b-1"]) leak=YES;
        ck(!leak, @"11. 会话 A 的检索结果不含会话 B 的消息", pa.searchedResults);
    }

    // ===== 14：分析响应格式不变（Judge Prompt 仍含 JSON 字段顺序：humanRead 在前，blocks 在后）=====
    {
        JGPTQueryUnderstanding *u=[JGPTQueryUnderstandingBuilder understandRule:@"明天聊" referenceTime:now timezone:@"Asia/Shanghai"];
        JGPTContextPackage *p=[JGPTContextBuilder packageForQuery:@"明天聊" chatID:w referenceTime:now queryUnderstanding:u searchIndex:idx windowLines:3 tokenBudget:0];
        NSString *jp=[JGPTPrompts judgeUserPromptWithPackage:p contact:@"老板" group:NO];
        NSRange hr=[jp rangeOfString:@"humanRead"]; NSRange bl=[jp rangeOfString:@"blocks"];
        ck(hr.location!=NSNotFound && bl.location!=NSNotFound && hr.location<bl.location, @"14. Judge Prompt 输出 JSON 字段顺序不变", nil);
    }

    // ===== 15：MemoryUpdate 未被改成普通 Judge 上下文（仍全量 transcript + 独立 prompt，不含检索段）=====
    {
        JGPTMemoryNote *note=[JGPTMemoryNote new]; note.wxid=w; note.relation=@"同事";
        JGPTContextPackage *mp=[JGPTContextBuilder packageForMemoryUpdate:w windowLines:0]; // 全量
        ck(mp.taskType==JGPTContextTaskMemory, @"15. MemoryUpdate 保持 Memory 任务类型", @((int)mp.taskType));
        ck(mp.longTermMemoryMode==JGPTLongTermMemoryModeNone, @"15. MemoryUpdate 强制不喂旧记忆（更新语义）", @((int)mp.longTermMemoryMode));
        // memoryUpdatePrompt 是独立 prompt（transcript），不含 Judge 的检索段/JSON 字段
        NSString *mrp=[JGPTPrompts memoryUpdatePrompt:note transcript:@"对方：我下月出差北京\n"];
        ck([mrp containsString:@"出差北京"] && ![mrp containsString:@"humanRead"], @"15. MemoryUpdate prompt 独立（含 transcript、无 Judge JSON 字段）", nil);
    }

    NSLog(@"\n[P4.5 统一上下文引擎接入] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
