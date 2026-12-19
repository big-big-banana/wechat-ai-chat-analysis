#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTAssistantStore.h"
static NSString *dir;
static NSUInteger passed, failed;
@interface EvidenceStore : JGPTMemoryStore @end
@implementation EvidenceStore
- (NSString *)directory { return dir; }
@end
@interface EvidenceAssistant : JGPTAssistantStore @end
@implementation EvidenceAssistant
- (NSString *)path { return [dir stringByAppendingPathComponent:@"assistant.json"]; }
@end
static void check(BOOL ok,NSString *name){ if(ok)passed++;else failed++;NSLog(@"%@ %@",ok?@"PASS":@"FAIL",name); }
static NSDictionary *ref(NSString *kind,NSString *chat,NSString *id){return @{@"kind":kind,@"chatID":chat,@"id":id};}
static JGPTMemoryItem *item(NSString *content,NSString *source,double time){JGPTMemoryItem *m=[JGPTMemoryItem new];m.chatID=@"design";m.accountID=@"owner";m.subjectID=@"designer";m.type=JGPTMemoryTypePromise;m.content=content;m.sourceMessageIds=@[source];m.changeKind=@"new";m.evidenceTime=time;return m;}
int main(int argc,const char **argv){@autoreleasepool{
    if(argc!=2)return 2;dir=@(argv[1]);EvidenceStore *store=[EvidenceStore new];EvidenceAssistant *assistant=[EvidenceAssistant new];
    [store insertHistoryEntries:@[@{@"messageKey":@"a",@"accountID":@"owner",@"content":@"周三发送色卡",@"timestamp":@100},@{@"messageKey":@"b",@"accountID":@"owner",@"content":@"改到周五发送色卡",@"timestamp":@200}] for:@"design"];
    [store insertHistoryEntries:@[@{@"messageKey":@"c",@"accountID":@"other-owner",@"content":@"不同账号的信息",@"timestamp":@300}] for:@"other"];
    NSSet *scope=[NSSet setWithArray:@[@"design",@"other"]];
    __block NSDictionary *event=@{@"id":@"event-a",@"chatID":@"design",@"title":@"发送色卡",@"status":@"open",@"references":@[ref(@"message",@"design",@"a")]};
    NSDictionary *(^lookup)(NSString *)=^NSDictionary *(NSString *key){return [event[@"id"] isEqual:key]?event:nil;};
    NSDictionary *(^snapshot)(NSDictionary *)=^NSDictionary *(NSDictionary *r){return [JGPTAssistantStore currentEvidenceRef:r scope:scope account:@"owner" memoryStore:store assistantStore:assistant eventLookup:lookup];};
    BOOL (^valid)(NSDictionary *)=^BOOL(NSDictionary *r){return [JGPTAssistantStore evidenceRef:r matchesCurrent:snapshot(r)];};
    NSDictionary *message=ref(@"message",@"design",@"a"),*good=snapshot(message);
    check(good && valid(good) && !valid(message),@"N39 版本摘要可验证，缺版本的旧引用不得重放");
    check(!snapshot(ref(@"message",@"other",@"c")) && !snapshot(ref(@"message",@"design",@"missing")),@"N40 跨账号和缺失原文均拒绝");
    NSDictionary *er=snapshot(ref(@"event",@"design",@"event-a"));check(er && valid(er),@"N41 有原文的事件可作为证据");
    check(![JGPTAssistantStore currentEvidenceRef:er scope:[NSSet set] account:@"owner" memoryStore:store assistantStore:assistant eventLookup:lookup],@"N42 撤权拒绝事件");
    NSMutableDictionary *changed=[event mutableCopy];changed[@"status"]=@"cancelled";event=changed;
    check(!valid(er) && snapshot(er),@"N43 事件取消后旧回答失效，新状态仍可查询");
    changed=[event mutableCopy];changed[@"references"]=@[ref(@"message",@"design",@"missing")];event=changed;
    check(!snapshot(er),@"N44 事件仍存在但引用悬空时拒绝");
    JGPTMemoryItem *first=item(@"周三发送色卡",@"a",100);[store applyMemoryOps:[JGPTMemoryResolver resolveCandidate:first relatedMemories:@[]]];
    NSDictionary *memory=snapshot(ref(@"memory",@"design",first.memoryId));check(memory && valid(memory),@"N45 原始记忆依据有效");
    JGPTMemoryItem *next=item(@"周五发送色卡",@"b",200);next.changeKind=@"update";next.targetMemoryId=first.memoryId;[store applyMemoryOps:[JGPTMemoryResolver resolveCandidate:next relatedMemories:[store itemsForChatID:@"design"]]];
    check(!valid(memory) && snapshot(memory) && snapshot(ref(@"memory",@"design",next.memoryId)),@"N46 记忆更正后旧引用不可重放，历史和新版仍可查询");
    NSDictionary *now=snapshot(ref(@"memory",@"design",next.memoryId));[store deleteItem:next.memoryId chatID:@"design"];
    check(!valid(now),@"N47 删除记忆后旧引用失效");
    NSString *cid=[assistant createConversation];[assistant appendMessage:@{@"role":@"user",@"content":@"我偏好纯色"} toConversation:cid];NSString *mid=[[assistant conversation:cid][@"messages"] lastObject][@"messageId"];
    NSDictionary *personal=[assistant savePersonalMemory:@"偏好纯色" identifier:nil sourceConversation:cid sourceMessage:mid];
    NSDictionary *pr=snapshot(ref(@"personalMemory",@"",personal[@"id"]));check(pr && valid(pr),@"N48 个人资料来源可验证");
    [assistant deleteConversation:cid];check(!valid(pr),@"N49 删除个人来源对话后不能重放");
    check([[JGPTAssistantStore evidenceRevision:@{@"b":@2,@"a":@1}] isEqual:[JGPTAssistantStore evidenceRevision:@{@"a":@1,@"b":@2}]],@"N50 规范版本摘要不受字典顺序影响");
    NSArray *transcript=@[@{@"messageKey":@"p1",@"accountID":@"owner",@"senderID":@"designer",@"directionVerified":@YES,@"timestamp":@100,@"content":@"假如我在巴黎开店"},@{@"messageKey":@"p2",@"accountID":@"owner",@"senderID":@"peer",@"directionVerified":@YES,@"timestamp":@200,@"content":@"我明天提交配色方案"}];
    NSDictionary *candidate=@{@"type":@"promise",@"assertionKind":@"self_report",@"subjectID":@"peer",@"primarySourceId":@"p2",@"evidenceText":@"我明天提交配色方案",@"sourceMessageIds":@[@"p2"],@"changeKind":@"new",@"targetMemoryId":@""};
    check([JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:candidate transcript:transcript]!=nil,@"N51 本人完整承诺可追溯");
    NSMutableDictionary *bad=[candidate mutableCopy];bad[@"subjectID"]=@"designer";
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N52 另一人的自述不能冒充主体");
    bad=[candidate mutableCopy];bad[@"primarySourceId"]=@"p1";bad[@"subjectID"]=@"designer";bad[@"sourceMessageIds"]=@[@"p1"];bad[@"evidenceText"]=@"我在巴黎开店";
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N53 去掉条件限定的截断引用被拒绝");
    bad=[candidate mutableCopy];bad[@"assertionKind"]=@"hypothesis";
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N54 假设分类不作为自述事实");
    bad=[candidate mutableCopy];[bad removeObjectForKey:@"changeKind"];
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N55 缺操作分类不能默认为新事实");
    bad=[candidate mutableCopy];bad[@"targetMemoryId"]=@"unknown";
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N56 新事实不能夹带变更目标");
    bad=[candidate mutableCopy];bad[@"assertionKind"]=@"inference";
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:bad transcript:transcript],@"N57 推断不能写成承诺");
    check(![JGPTMemoryResolver verifiedPrimaryEvidenceForCandidate:candidate transcript:[transcript arrayByAddingObject:transcript.lastObject]],@"N58 重复来源 ID 不能证明唯一原文");
    NSDictionary *a=@{@"messageKey":@"batch-a",@"accountID":@"owner",@"timestamp":@100,@"content":@"排版需求"};
    NSDictionary *b=@{@"messageKey":@"batch-b",@"accountID":@"owner",@"timestamp":@200,@"content":@"周末定稿"};
    NSDictionary *c=@{@"messageKey":@"batch-c",@"accountID":@"owner",@"timestamp":@150,@"content":@"刚导入的早期反馈"};
    NSDictionary *firstBatch=[JGPTMemoryStore nextExtractionBatch:@[a,b] processed:[NSSet set] maxMessages:1 characterBudget:1000];
    check([firstBatch[@"entries"] isEqual:@[a]] && [firstBatch[@"identities"] count]==1,@"N59 自动批次按上限选择未处理消息");
    NSData *checkpoint=[NSJSONSerialization dataWithJSONObject:firstBatch[@"identities"] options:0 error:nil];
    NSArray *restarted=[NSJSONSerialization JSONObjectWithData:checkpoint options:0 error:nil];
    NSSet *processed=[NSSet setWithArray:restarted];
    NSDictionary *late=[JGPTMemoryStore nextExtractionBatch:@[a,c,b] processed:processed maxMessages:2 characterBudget:1000];
    check([late[@"entries"] isEqual:@[c,b]],@"N60 重启后历史前插不跳过，已处理原文不重复发送");
    NSMutableDictionary *edited=[a mutableCopy];edited[@"content"]=@"排版需求已纠正";
    NSDictionary *revised=[JGPTMemoryStore nextExtractionBatch:@[edited,b] processed:processed maxMessages:1 characterBudget:1000];
    check([revised[@"entries"] isEqual:@[edited]],@"N61 同一ID内容变化需重新核验");
    check(![JGPTMemoryStore nextExtractionBatch:@[a,a] processed:[NSSet set] maxMessages:2 characterBudget:1000],@"N62 冲突ID不会分别进入模型");
    check(![JGPTMemoryStore nextExtractionBatch:@[a] processed:[NSSet set] maxMessages:2 characterBudget:80],@"N63 单条超预算暂停，不截断不推进");
    NSSet *all=[processed setByAddingObjectsFromArray:late[@"identities"]];
    check([[JGPTMemoryStore nextExtractionBatch:@[a,c,b] processed:all maxMessages:2 characterBudget:1000][@"entries"] count]==0,@"N64 已成功处理的历史不会再次发给模型");
    JGPTMemoryItem *v1=item(@"周一送印样",@"v1",1000), *v2=item(@"周二送印样",@"v2",1100), *v3=item(@"周四送印样",@"v3",1200);
    v2.changeKind=@"update";v3.changeKind=@"correct";v2.targetMemoryId=v1.memoryId;v3.targetMemoryId=v1.memoryId;
    NSArray *chain=[JGPTMemoryResolver resolveCandidates:@[v3,v1,v2] relatedMemories:@[]];
    check(chain.count==3 && [store applyMemoryOps:chain] && [[store itemWithId:v1.memoryId].supersededBy isEqual:v2.memoryId] && [[store itemWithId:v2.memoryId].supersededBy isEqual:v3.memoryId] && [store itemWithId:v3.memoryId].status==JGPTMemoryStatusActive,@"N65 乱序同批两次变更形成连续版本链（原子写入）");
    NSArray *allVersions=[store itemsForChatID:@"design"];
    check([JGPTMemoryResolver resolveCandidates:@[v1,v2,v3] relatedMemories:allVersions].count==0,@"N66 同批重放不产生重复版本");
    JGPTMemoryItem *w1=item(@"约周一寄材料",@"w1",1300), *w2=item(@"改周三寄材料",@"w2",1400), *w3=item(@"取消寄材料",@"w3",1500);
    w2.changeKind=@"update";w2.targetMemoryId=w1.memoryId;w3.changeKind=@"cancel";w3.targetMemoryId=w1.memoryId;
    NSArray *cancelChain=[JGPTMemoryResolver resolveCandidates:@[w3,w2,w1] relatedMemories:allVersions];
    check([store applyMemoryOps:cancelChain resultsOut:[NSMutableDictionary dictionary]] && [[store itemWithId:w2.memoryId].supersededBy isEqual:w3.memoryId] && [store itemWithId:w3.memoryId].status==JGPTMemoryStatusExpired,@"N67 同批改期后取消保留版本且不活跃（计数写入）");
    JGPTMemoryItem *foreign=item(@"不同人改期",@"foreign",1600);foreign.subjectID=@"another";foreign.changeKind=@"update";foreign.targetMemoryId=v3.memoryId;
    check([store applyMemoryOps:[JGPTMemoryResolver resolveCandidates:@[foreign] relatedMemories:[store itemsForChatID:@"design"]]] && [store itemWithId:foreign.memoryId].status==JGPTMemoryStatusDisputed && [store itemWithId:v3.memoryId].status==JGPTMemoryStatusActive,@"N68 同批解析仍禁止跨主体修改");
    NSString *endpoint=@"https://example.test/v1";
    check([assistant setConnected:YES chat:@"new-contact" endpoint:endpoint account:@"owner"] && [assistant setConnected:YES chat:@"second-contact" endpoint:endpoint account:@"owner"], @"接入两个联系人无需已有历史");
    check([[assistant externalChatIDsForEndpoint:endpoint account:@"owner"] containsObject:@"new-contact"] && ![[assistant externalChatIDsForEndpoint:endpoint account:@"other-owner"] containsObject:@"new-contact"], @"接入仅绑定当前账号和模型接口");
    NSUInteger generation=assistant.authorizationGeneration;
    check([assistant setConnected:NO chat:@"new-contact" endpoint:endpoint account:@"owner"] && assistant.authorizationGeneration>generation && ![assistant.authorizedChatIDs containsObject:@"new-contact"] && [[assistant externalChatIDsForEndpoint:endpoint account:@"owner"] containsObject:@"second-contact"], @"取消接入撤销单个联系人且保留其他授权");
    EvidenceAssistant *reloaded=[EvidenceAssistant new];
    check([[reloaded externalChatIDsForEndpoint:endpoint account:@"owner"] containsObject:@"second-contact"] && ![[reloaded externalChatIDsForEndpoint:endpoint account:@"owner"] containsObject:@"new-contact"], @"接入和撤销在重启后仍生效");
    NSLog(@"Stage4 PASS %lu FAIL %lu",passed,failed);
}return failed?1:0;}
