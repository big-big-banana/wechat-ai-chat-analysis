// P3.3 混合检索测试（Mac 本地，注入内存数据，验证实际检索结果）。
// 跑法：clang -fobjc-arc -ISources -ISources/time -ISources/search \
//   Sources/time/JGPTTimeSemantics.m Sources/search/JGPTSearchIndex.m \
//   Sources/JGPTMemoryStore.m Sources/JGPTMemoryExtractor.m Sources/JGPTMemoryResolver.m \
//   tests/JGPTSearchTests.m -o /tmp/jgptsearch && /tmp/jgptsearch
// 注意：JGPTMemoryStore 依赖 JGPTModels + JGPTCommon，编译时一并带上。
#import <Foundation/Foundation.h>
#import "JGPTSearchIndex.h"
#import "JGPTMemoryStore.h"
@interface JGPTMemoryStore (TestSeed)
+ (void)testSeedHistory:(NSArray *)entries forChat:(NSString *)chat;
@end
static int gP=0,gF=0;
static void ck(BOOL ok, NSString *n, NSString *d){ if(ok){gP++;NSLog(@"  PASS %@",n);} else {gF++;NSLog(@"  FAIL %@ —— %@",n,d);} }

int main(void){
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSString *wxid = @"wxid_test_p3";
    // 种一批历史（含 messageKey + timestamp），覆盖场景 11/12
    NSArray *hist = @[
        @{ @"role":@"user", @"content":@"我昨天去了上海开会", @"messageKey":@"svr-1", @"timestamp":@((double)1796832000) }, // 12-10
        @{ @"role":@"user", @"content":@"下周打算去北京", @"messageKey":@"svr-2", @"timestamp":@((double)1796832000) },
        @{ @"role":@"assistant", @"content":@"好，记得带工牌", @"messageKey":@"svr-3", @"timestamp":@((double)1796832001) },
        @{ @"role":@"user", @"content":@"上个月我提过想换手机", @"messageKey":@"svr-4", @"timestamp":@((double)1794000000) }, // 11-06
    ];
    [JGPTMemoryStore testSeedHistory:hist forChat:wxid];
    // 种一条记忆（来源 svr-4，可回溯）
    // 直接写 memory_items：用 applyMemoryOps 加一条 event
    JGPTMemoryItem *m = [JGPTMemoryItem new];
    m.memoryId = @"mem-1"; m.chatID = wxid; m.type = JGPTMemoryTypeEvent;
    m.content = @"11月初提到想换手机"; m.sourceMessageIds = @[@"svr-4"];
    m.confidence = 0.9; m.status = JGPTMemoryStatusActive; m.createdAt = 1794000000; m.occurredAt = 1794000000;
    JGPTMemoryOp *op = [JGPTMemoryOp new]; op.op = JGPTMemoryOpAdd; op.target = m;
    ck([store applyMemoryOps:@[op]], @"种记忆成功", @"");

    JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:wxid];

    // 场景11："我们昨天聊了什么"（关键词"上海/开会" + 时间昨天）
    {
        double now = 1796918400.0; // 2026-12-11 00:00 Asia/Shanghai; history fixture is 2026-12-10
        JGPTTimeRef *tr = [JGPTRelativeTime resolve:@"昨天" referenceTime:now timezone:@"Asia/Shanghai"];
        NSArray<JGPTSearchResult *> *rs = [idx search:@"上海 开会"
            backends:JGPTSearchBackendKeyword|JGPTSearchBackendTime|JGPTSearchBackendMemory
            limit:5 timeRange:tr];
        BOOL foundShanghai = NO;
        for (JGPTSearchResult *r in rs) if ([r.content containsString:@"上海"]) foundShanghai = YES;
        ck(rs.count>0 && foundShanghai, @"场景11 关键词+时间检索到‘上海’", [NSString stringWithFormat:@"n=%lu", (unsigned long)rs.count]);
        // 原文回溯：第一条原文结果 sourceVerified=是
        JGPTSearchResult *firstMsg = nil;
        for (JGPTSearchResult *r in rs) if ([r.kind isEqualToString:@"message"]) { firstMsg=r; break; }
        ck(firstMsg && firstMsg.sourceVerified, @"场景11 原文结果 sourceVerified=是", @"");
    }

    // 场景12 + 记忆回溯："之前提到的那件事"（查记忆，验证 sourceMessageIds 指向真实原文）
    {
        NSArray<JGPTSearchResult *> *rs = [idx search:@"换手机"
            backends:JGPTSearchBackendKeyword|JGPTSearchBackendMemory limit:5 timeRange:[JGPTTimeRef unknown]];
        JGPTSearchResult *memHit = nil;
        for (JGPTSearchResult *r in rs) if ([r.kind isEqualToString:@"memory"] && [r.content containsString:@"换手机"]) { memHit=r; break; }
        ck(memHit != nil, @"场景12 记忆检索命中‘换手机’", @"");
        ck(memHit.sourceVerified, @"场景12 记忆来源(svr-4)能回溯到真实原文", [memHit.sourceIds description]);
        // 不存在的来源 → 未验证
        JGPTMemoryItem *bad = [JGPTMemoryItem new];
        bad.memoryId=@"mem-bad"; bad.chatID=wxid; bad.type=JGPTMemoryTypeEvent; bad.content=@"虚构事件";
        bad.sourceMessageIds=@[@"svr-999"]; bad.confidence=0.5; bad.status=JGPTMemoryStatusActive;
        JGPTMemoryOp *op2=[JGPTMemoryOp new]; op2.op=JGPTMemoryOpAdd; op2.target=bad;
        [store applyMemoryOps:@[op2]];
        NSArray *rs2 = [idx search:@"虚构事件" backends:JGPTSearchBackendMemory limit:5 timeRange:[JGPTTimeRef unknown]];
        JGPTSearchResult *badHit = nil;
        for (JGPTSearchResult *r in rs2) if ([r.content containsString:@"虚构事件"]) { badHit=r; break; }
        ck(badHit && !badHit.sourceVerified, @"不存在来源 → sourceVerified=否（防假溯源）", [badHit.sourceIds description]);
    }

    // P4 预留：contextCandidates 应过滤掉“来源未验证”的记忆
    {
        NSArray<JGPTSearchResult *> *rs = [idx search:@"换手机" backends:JGPTSearchBackendMemory limit:10 timeRange:[JGPTTimeRef unknown]];
        NSArray<JGPTContextCandidate *> *cands = [idx contextCandidates:rs tokenBudget:0];
        BOOL badExcluded = YES;
        for (JGPTContextCandidate *c in cands) if ([c.result.content containsString:@"虚构事件"]) badExcluded = NO;
        ck(badExcluded, @"P4 contextCandidates 排除未验证来源的记忆", [NSString stringWithFormat:@"n=%lu", (unsigned long)cands.count]);
    }

    // 诊断接口
    {
        NSDictionary *d = [idx diagnostics];
        ck([(NSNumber *)d[@"historyCount"] integerValue] >= 4, @"diagnostics 返回历史条数", [d description]);
    }

    NSLog(@"\n[P3.3 混合检索] PASS=%d FAIL=%d", gP, gF);
    return gF?1:0;
}
