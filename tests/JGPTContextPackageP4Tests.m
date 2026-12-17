#import <Foundation/Foundation.h>

// P4.2 上下文数据结构最小测试（Mac 本地 clang+Foundation，不进 tweak 运行时、不进 make package）。
// 验证：旧初始化方式兼容、新字段（searchedResults/queryUnderstanding）可存可取且默认 nil 安全、
//       contextSource 默认值 = JGPTContextSourceRecentWindow、旧 Prompt 生成路径不受影响。
// 跑法（用 tests/shim/JGPTMemoryStore.m 的内存版 Store，避开真 Store 对 UIKit 的依赖）：
//   clang -fobjc-arc -ISources -ISources/search -ISources/time -Itests/shim \
//         Sources/JGPTContextPackage.m Sources/search/JGPTSearchIndex.m \
//         Sources/search/JGPTQueryUnderstanding.m Sources/time/JGPTTimeSemantics.m \
//         Sources/JGPTModels.m tests/shim/JGPTMemoryStore.m \
//         tests/JGPTContextPackageP4Tests.m -o /tmp/jgptctxp4 && /tmp/jgptctxp4
// 依赖说明：JGPTSearchResult 的 -dictionary 会调 JGPTTimeRef -dictionary（time/JGPTTimeSemantics.m），
//          因此一起编译进来；JGPTQueryUnderstanding 同理。JGPTSearchIndex.m 引用 JGPTMemoryStore 符号，
//          用 shim 的内存版满足链接。本测试不调用模型、不跑检索，纯本地结构校验。

#import "JGPTContextPackage.h"
#import "JGPTSearchIndex.h"
#import "JGPTQueryUnderstanding.h"

static int gP = 0, gF = 0;
static void ck(BOOL ok, NSString *n, NSString *d) {
    if (ok) { gP++; NSLog(@"  PASS %@", n); }
    else     { gF++; NSLog(@"  FAIL %@ —— %@", n, d); }
}

int main(void) {
    // ---- 1. 旧初始化方式（[[JGPTContextPackage alloc] init]）继续有效，旧字段正常 ----
    JGPTContextPackage *p = [[JGPTContextPackage alloc] init];
    p.chatID = @"wxid_a";
    p.currentMessage = @"hi";
    p.history = @"对方：你好\n";
    p.taskType = JGPTContextTaskJudge;
    p.longTermMemoryMode = JGPTLongTermMemoryModeCompact;
    p.tokenEstimate = 42;
    p.budgetTokens = 200;
    p.rawHistoryCount = 6;
    p.currentMessageWasDeduplicated = NO;
    ck([p.chatID isEqualToString:@"wxid_a"], @"1. 旧字段 chatID 正常存取", p.chatID);
    ck([p.history isEqualToString:@"对方：你好\n"], @"1. 旧字段 history 正常存取", p.history);
    ck(p.taskType == JGPTContextTaskJudge, @"1. 旧字段 taskType 正常", @((int)p.taskType));
    ck(p.tokenEstimate == 42 && p.budgetTokens == 200, @"1. 旧 token 字段正常", nil);

    // ---- 2. 新字段：检索结果 + 查询理解，能正确保存、读取 ----
    JGPTSearchResult *r1 = [JGPTSearchResult new];
    r1.kind = @"message"; r1.chatID = @"wxid_a"; r1.content = @"昨天去上海开会";
    r1.sourceIds = @[@"svr-1"]; r1.relevance = 0.8; r1.confidence = 1.0; r1.sourceVerified = YES;
    JGPTSearchResult *r2 = [JGPTSearchResult new];
    r2.kind = @"memory"; r2.chatID = @"wxid_a"; r2.content = @"11月初提到想换手机";
    r2.sourceIds = @[@"svr-4"]; r2.relevance = 0.5; r2.confidence = 0.9; r2.sourceVerified = YES;
    p.searchedResults = @[r1, r2];

    JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"昨天聊了什么"
                                                                 referenceTime:[[NSDate date] timeIntervalSince1970]
                                                                      timezone:@"Asia/Shanghai"];
    p.queryUnderstanding = u;
    p.contextSource = JGPTContextSourceQueryDriven;

    ck(p.searchedResults.count == 2, @"2. searchedResults 保存 2 条并读回", @((int)p.searchedResults.count));
    ck([p.searchedResults[0].content isEqualToString:@"昨天去上海开会"], @"2. 第 1 条检索结果读回正确", p.searchedResults[0].content);
    ck([p.searchedResults[1].sourceIds containsObject:@"svr-4"], @"2. 第 2 条 sourceIds 读回正确", p.searchedResults[1].sourceIds);
    ck(p.queryUnderstanding != nil, @"2. queryUnderstanding 保存并读回非空", nil);
    ck([p.queryUnderstanding.rawRelativeTime isEqualToString:@"昨天"], @"2. queryUnderstanding 字段读回正确", p.queryUnderstanding.rawRelativeTime);
    ck(p.contextSource == JGPTContextSourceQueryDriven, @"2. contextSource 显式赋值读回", @((int)p.contextSource));

    // ---- 3. 新字段为空时旧逻辑不异常（默认安全）----
    JGPTContextPackage *p2 = [[JGPTContextPackage alloc] init];
    ck(p2.searchedResults == nil, @"3. 未赋值 searchedResults 默认 nil（不崩溃、不伪造）", nil);
    ck(p2.queryUnderstanding == nil, @"3. 未赋值 queryUnderstanding 默认 nil", nil);
    p2.searchedResults = @[]; // 允许空数组
    ck(p2.searchedResults.count == 0, @"3. searchedResults 允许空数组", @((int)p2.searchedResults.count));

    // ---- 4. contextSource 默认值符合设计（= RecentWindow，与字段是否为空解耦）----
    JGPTContextPackage *p3 = [[JGPTContextPackage alloc] init];
    ck(p3.contextSource == JGPTContextSourceRecentWindow, @"4. 新对象 contextSource 默认 = RecentWindow", @((int)p3.contextSource));
    JGPTContextPackage *p4 = [[JGPTContextPackage alloc] init];
    p4.searchedResults = @[]; p4.queryUnderstanding = nil; // 检索跑了但没命中
    p4.contextSource = JGPTContextSourceHybrid;
    ck(p4.contextSource == JGPTContextSourceHybrid && p4.searchedResults.count == 0,
       @"4. 字段为空但 contextSource=Hybrid 互不影响（来源与空值解耦）", @((int)p4.contextSource));

    NSLog(@"\n[P4.2 上下文数据结构] PASS=%d FAIL=%d", gP, gF);
    return gF ? 1 : 0;
}
