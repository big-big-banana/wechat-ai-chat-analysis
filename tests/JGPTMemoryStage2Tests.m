#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTSearchIndex.h"
static NSString *directory;
static NSUInteger passed, failed;
@interface FixtureStore : JGPTMemoryStore @end
@implementation FixtureStore
- (NSString *)directory { return directory; }
@end
static FixtureStore *store;
@interface FixtureIndex : JGPTSearchIndex @end
@implementation FixtureIndex
- (JGPTMemoryStore *)store { return store; }
@end
static void check(BOOL ok, NSString *name) { if (ok) passed++; else failed++; NSLog(@"%@ %@", ok?@"PASS":@"FAIL",name); }
static JGPTMemoryItem *item(NSString *subject, NSString *content, NSString *source, double time) {
    JGPTMemoryItem *m = [JGPTMemoryItem new]; m.chatID=@"fixture"; m.subjectID=subject; m.content=content; m.type=JGPTMemoryTypePromise;
    m.sourceMessageIds=@[source]; m.evidenceTime=time; m.changeKind=@"new"; return m;
}
static NSArray *resolve(JGPTMemoryItem *m) { return [JGPTMemoryResolver resolveCandidate:m relatedMemories:[store itemsForChatID:m.chatID]]; }
static BOOL save(JGPTMemoryItem *m) { return [store applyMemoryOps:resolve(m) resultsOut:[NSMutableDictionary dictionary]]; }
int main(int argc,const char **argv) {@autoreleasepool {
    if (argc!=2) return 2; directory=@(argv[1]); store=[FixtureStore new];
    [store insertHistoryEntries:@[@{@"messageKey":@"s1",@"content":@"周二交预算",@"timestamp":@100},@{@"messageKey":@"s2",@"content":@"改到周四交预算",@"timestamp":@200},@{@"messageKey":@"s3",@"content":@"预算不用交了",@"timestamp":@300},@{@"messageKey":@"s4",@"content":@"窗台有花",@"timestamp":@400}] for:@"fixture"];
    JGPTMemoryItem *first=item(@"alice",@"周二交预算",@"s1",100);
    check(save(first),@"N21 初始事项成功写入");
    JGPTMemoryItem *duplicate=item(@"alice",@"周二交预算",@"s1",100);
    check(save(duplicate) && [store itemsForChatID:@"fixture"].count==1,@"N22 重放不产生新版本");
    JGPTMemoryItem *next=item(@"alice",@"交预算改到周四",@"s2",200); next.changeKind=@"update"; next.targetMemoryId=first.memoryId;
    check(save(next) && [store activeItemsForChatID:@"fixture"].count==1 && [[store itemWithId:first.memoryId].supersededBy isEqual:next.memoryId],@"N23 延期形成有明确目标的版本链");
    JGPTMemoryItem *stale=item(@"alice",@"原约定为周三",@"s1",90); stale.changeKind=@"correct"; stale.targetMemoryId=next.memoryId;
    check(save(stale) && [store itemWithId:stale.memoryId].status==JGPTMemoryStatusDisputed && [store itemWithId:next.memoryId].status==JGPTMemoryStatusActive,@"N24 迟到旧证据不能覆盖当前版本");
    JGPTMemoryItem *wrong=item(@"bob",@"交预算取消",@"s3",300); wrong.changeKind=@"cancel"; wrong.targetMemoryId=next.memoryId;
    check(save(wrong) && [store itemWithId:wrong.memoryId].status==JGPTMemoryStatusDisputed && [store itemWithId:next.memoryId].status==JGPTMemoryStatusActive,@"N25 另一主体不能取消他人的事项");
    JGPTMemoryItem *cancel=item(@"alice",@"预算已经取消",@"s3",300); cancel.changeKind=@"cancel"; cancel.targetMemoryId=next.memoryId;
    check(save(cancel) && [store activeItemsForChatID:@"fixture"].count==0 && [store itemWithId:cancel.memoryId].status==JGPTMemoryStatusExpired,@"N26 取消保留证据，当前事项失效");
    store=[FixtureStore new]; check([[store itemWithId:next.memoryId].supersededBy isEqual:cancel.memoryId] && [[store itemWithId:cancel.memoryId].subjectID isEqual:@"alice"],@"N27 重启保留主体、版本及取消关系");
    JGPTMemoryItem *partial=item(@"alice",@"窗台有花",@"s4",400); partial.sourceMessageIds=@[@"s4",@"missing"];
    JGPTMemoryItem *complete=item(@"alice",@"窗台的花",@"s4",400);
    check(save(partial) && save(complete) && ![store hasCompleteSourcesForItem:partial] && [store hasCompleteSourcesForItem:complete],@"N28 部分证据与完整证据准确区分");
    FixtureIndex *idx=[[FixtureIndex alloc] initWithChatID:@"fixture"];
    NSArray *hits=[idx search:@"窗台" backends:JGPTSearchBackendMemory|JGPTSearchBackendKeyword limit:20 timeRange:[JGPTTimeRef unknown]];
    BOOL seenPartial=NO,seenComplete=NO,unrelated=NO;
    for(JGPTSearchResult *r in hits){if([r.memoryId isEqual:partial.memoryId])seenPartial=!r.sourceVerified;if([r.memoryId isEqual:complete.memoryId])seenComplete=r.sourceVerified;if([r.content containsString:@"预算"])unrelated=YES;}
    check(seenPartial && seenComplete && !unrelated,@"N29 不相干消息不因置信度而召回，部分来源标为未验证");
    BOOL injected=NO;for(JGPTContextCandidate *c in [idx contextCandidates:hits tokenBudget:0]) if([c.result.memoryId isEqual:partial.memoryId]) injected=YES;
    check(!injected,@"N30 部分来源记忆不进入模型候选");
    JGPTMemoryItem *a=item(@"alice",@"不同事件",@"s4",400),*b=item(@"alice",@"不同事件",@"s4",400);
    NSMutableDictionary *counts=[NSMutableDictionary dictionary];
    check([store applyMemoryOps:[resolve(a) arrayByAddingObjectsFromArray:resolve(b)] resultsOut:counts] && [counts[@"added"] integerValue]==1,@"N32 同批重复只写一次");
    [store logHistoryEntry:@{@"accountID":@"account-a",@"messageKey":@"owner-s1",@"content":@"账号甲的资料",@"timestamp":@500} forChat:@"fixture"];
    JGPTMemoryItem *owned=item(@"alice",@"账号甲的资料",@"owner-s1",500); owned.accountID=@"account-a";
    JGPTMemoryItem *other=item(@"alice",@"账号甲的资料",@"owner-s1",500); other.accountID=@"account-b";
    JGPTMemoryItem *legacy=item(@"alice",@"账号甲的资料",@"owner-s1",500);
    check(save(owned) && save(other) && save(legacy) && [store hasCompleteSourcesForItem:owned] && ![store hasCompleteSourcesForItem:other] && ![store hasCompleteSourcesForItem:legacy], @"N33 来源相同但账号不同或未知时不得标为已验证");
    store=[FixtureStore new]; check([[store itemWithId:owned.memoryId].accountID isEqual:@"account-a"],@"N34 重启保留来源所属账号");
    const double day=1797638400; // UTC 日期边界，明确用 UTC 验证
    [store insertHistoryEntries:@[@{@"messageKey":@"t1",@"content":@"边界资料",@"timestamp":@(day-1)},@{@"messageKey":@"t2",@"content":@"边界资料",@"timestamp":@(day)},@{@"messageKey":@"t3",@"content":@"边界资料",@"timestamp":@(day+86400)},@{@"messageKey":@"t4",@"content":@"边界资料"}] for:@"fixture"];
    JGPTTimeRef *tr=[JGPTTimeRef new]; tr.anchor=day; tr.precision=JGPTTimePrecisionDay; tr.timezone=@"UTC";
    NSArray *dated=[idx search:@"边界资料" backends:JGPTSearchBackendKeyword|JGPTSearchBackendTime limit:20 timeRange:tr];
    check(dated.count==1 && [[(JGPTSearchResult *)dated.firstObject sourceIds] isEqual:@[@"t2"]],@"N35 精确日期过滤，排除相邻日期及未知时间");
    NSLog(@"Stage2 PASS %lu FAIL %lu",passed,failed);
 }return failed?1:0;}
