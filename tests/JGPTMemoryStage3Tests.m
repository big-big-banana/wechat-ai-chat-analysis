#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTSearchIndex.h"
#import "JGPTAssistantStore.h"
static NSString *directory;
static NSUInteger passed, failed;
@interface RemovalStore : JGPTMemoryStore @end
@implementation RemovalStore
- (NSString *)directory { return directory; }
@end
static RemovalStore *store;
@interface RemovalAssistant : JGPTAssistantStore @end
@implementation RemovalAssistant
- (NSString *)path { return [directory stringByAppendingPathComponent:@"assistant-test.json"]; }
@end
@interface RemovalIndex : JGPTSearchIndex @end
@implementation RemovalIndex
- (JGPTMemoryStore *)store { return store; }
@end
static void check(BOOL ok, NSString *label) { if (ok) passed++; else failed++; NSLog(@"%@ %@",ok?@"PASS":@"FAIL",label); }
static JGPTMemoryItem *item(NSString *chat, NSString *content, NSString *source) {
    JGPTMemoryItem *m=[JGPTMemoryItem new]; m.chatID=chat; m.content=content; m.sourceMessageIds=@[source]; m.subjectID=@"member-A"; m.accountID=@"fixture-account"; m.type=JGPTMemoryTypePreference; return m;
}
static JGPTMemoryOp *op(JGPTMemoryItem *m,JGPTMemoryOpType kind) { JGPTMemoryOp *o=[JGPTMemoryOp new]; o.op=kind;o.target=m;return o; }
int main(int argc,const char **argv) {@autoreleasepool {
    if(argc!=2)return 2;directory=@(argv[1]);store=[RemovalStore new];
    [store insertHistoryEntries:@[@{@"messageKey":@"one",@"content":@"喜欢打乒乓球，也喜欢吃面",@"accountID":@"fixture-account",@"timestamp":@100},@{@"messageKey":@"new",@"content":@"最近又喜欢打乒乓球了",@"accountID":@"fixture-account",@"timestamp":@300}] for:@"room"];
    JGPTMemoryItem *old=item(@"room",@"喜欢打乒乓球",@"one"),*different=item(@"room",@"喜欢吃面",@"one");
    check([store applyMemoryOps:@[op(old,JGPTMemoryOpAdd),op(different,JGPTMemoryOpAdd)]] && [store hasCompleteSourcesForItem:old],@"R31 原文证据及两个独立事实存在");
    check(![store deleteItem:old.memoryId chatID:@"other"] && [store deleteItem:old.memoryId chatID:@"room"],@"R32 只允许指定会话显式移除");
    check([store itemWithId:old.memoryId]==nil && ![store hasCompleteSourcesForItem:old] && [store historyFor:@"room"].count==2 && [store itemWithId:different.memoryId],@"R33 隐藏移除结果，原文与其他事实不变");
    NSString *p=[directory stringByAppendingPathComponent:@"memory_items.json"];
    NSDictionary *disk=[NSJSONSerialization JSONObjectWithData:[NSData dataWithContentsOfFile:p] options:0 error:nil];
    BOOL retained=NO; for(NSDictionary *row in disk[@"room"]) if([row[@"memoryId"] isEqual:old.memoryId]) retained=[row[@"removedAt"] doubleValue]>0 && [row[@"content"] isEqual:old.content] && [row[@"removedPreviousStatus"] integerValue]==JGPTMemoryStatusActive;
    check(retained,@"R34 本地移除标记与原数据同一原子文件保存");
    store=[RemovalStore new]; check([store itemWithId:old.memoryId]==nil && [store itemsForChatID:@"room"].count==1,@"R35 重启仍隐藏");
    JGPTMemoryItem *replay=item(@"room",old.content,@"one");NSMutableDictionary *counts=[NSMutableDictionary dictionary];
    check([store applyMemoryOps:@[op(replay,JGPTMemoryOpAdd)] resultsOut:counts] && [counts[@"added"] integerValue]==0 && [store itemsForChatID:@"room"].count==1,@"R36 回填同证据不复活、不虚报新增");
    check([store applyMemoryOps:@[op(replay,JGPTMemoryOpAdd)]] && [store itemsForChatID:@"room"].count==1,@"R37 自动提取另一写入入口同样阻止复活");
    old.content=@"旧回调改写内容";
    check(![store applyMemoryOps:@[op(old,JGPTMemoryOpUpdate)]] && ![store applyMemoryOps:@[op(old,JGPTMemoryOpUpdate)] resultsOut:counts] && ![store itemWithId:old.memoryId],@"R38 迟到更新不得复活已移除 ID");
    check(![store applyMemoryOps:@[op(old,JGPTMemoryOpAdd)]] && ![store applyMemoryOps:@[op(old,JGPTMemoryOpAdd)] resultsOut:counts],@"R39 已移除 UUID 不可重复利用");
    RemovalIndex *idx=[[RemovalIndex alloc] initWithChatID:@"room"];
    NSArray *hits=[idx search:@"乒乓球" backends:JGPTSearchBackendMemory|JGPTSearchBackendKeyword limit:10 timeRange:nil]; BOOL onlyRaw=hits.count>0; for(JGPTSearchResult *r in hits) if([r.kind isEqual:@"memory"]) onlyRaw=NO;
    check(onlyRaw,@"R40 移除派生记忆后原文仍可按独立授权检索");
    JGPTMemoryItem *fresh=item(@"room",@"喜欢打乒乓球",@"new");
    check([store applyMemoryOps:@[op(fresh,JGPTMemoryOpAdd)]] && [store itemWithId:fresh.memoryId]!=nil,@"R41 新原文可建立真实新记忆");
    RemovalAssistant *assistant=[RemovalAssistant new]; NSString *cid=[assistant createConversation];
    NSDictionary *validRef=@{@"kind":@"memory",@"chatID":@"room",@"id":fresh.memoryId};
    NSDictionary *invalidRef=@{@"kind":@"memory",@"chatID":@"room",@"id":old.memoryId};
    NSSet *scope=[NSSet setWithObject:@"room"];
    BOOL (^validate)(NSDictionary *) = ^BOOL(NSDictionary *ref){JGPTMemoryItem *m=[store itemWithId:ref[@"id"]];return [m.chatID isEqual:ref[@"chatID"]] && [store hasCompleteSourcesForItem:m];};
    NSDictionary *answer=@{@"role":@"assistant",@"content":@"合成回答",@"contextChatIDs":@[@"room"],@"references":@[],@"evidenceRefs":@[validRef]};
    check([assistant appendMessage:answer toConversation:cid],@"R42 持久化无引用但有证据依赖的答案");
    assistant=[RemovalAssistant new]; NSDictionary *saved=[[assistant conversation:cid][@"messages"] lastObject];
    check([JGPTAssistantStore canReplayMessage:saved authorized:scope validateReference:validate] && ![JGPTAssistantStore canReplayMessage:saved authorized:[NSSet set] validateReference:validate],@"R43 旧回答同时验证完整证据及授权");
    NSMutableDictionary *mixed=[answer mutableCopy];mixed[@"evidenceRefs"]=@[validRef,invalidRef];
    check(![JGPTAssistantStore canReplayMessage:mixed authorized:scope validateReference:validate],@"R44 未引用却参与生成的已移除依据仍令旧回答失效");
    [store deleteItem:fresh.memoryId chatID:@"room"];
    check(![JGPTAssistantStore canReplayMessage:saved authorized:scope validateReference:validate] && [[assistant conversation:cid][@"messages"] count]==1,@"R45 移除证据后拒绝重放但保留用户原对话");
    NSMutableDictionary *legacy=[answer mutableCopy];[legacy removeObjectForKey:@"evidenceRefs"];
    check(![JGPTAssistantStore canReplayMessage:legacy authorized:scope validateReference:validate],@"R46 缺少完整依赖的旧微信回答拒绝外发");
    double now=NSDate.date.timeIntervalSince1970; JGPTMemoryItem *timed=item(@"room",@"临时活动信息",@"new");timed.type=JGPTMemoryTypeState;timed.occurredAt=now-300;timed.validUntil=now-1;
    timed.eventTimeRef=@{@"anchor":@(timed.occurredAt),@"precision":@(JGPTTimePrecisionMonth),@"source":@(JGPTTimeSourceExplicit),@"timezone":@"Asia/Shanghai",@"confidence":@1};
    JGPTMemoryItem *unknown=item(@"room",@"其他临时活动",@"new");unknown.type=JGPTMemoryTypeState;unknown.validUntil=0;
    [store applyMemoryOps:@[op(timed,JGPTMemoryOpAdd),op(unknown,JGPTMemoryOpAdd)]];store=[RemovalStore new];
    check([[store itemWithId:timed.memoryId].eventTimeRef isEqual:timed.eventTimeRef] && [store itemWithId:timed.memoryId].validUntil==timed.validUntil,@"R47 时间精度时区及有效期可持久化");
    NSArray *active=[[store activeItemsForChatID:@"room"] valueForKey:@"memoryId"];
    check(![active containsObject:timed.memoryId] && [active containsObject:unknown.memoryId] && [store itemWithId:timed.memoryId]!=nil,@"R48 仅明确过期的状态不进入当前视图，未知期及原始记录保留");
    NSLog(@"Stage3 PASS %lu FAIL %lu",passed,failed);
 }return failed?1:0;}
