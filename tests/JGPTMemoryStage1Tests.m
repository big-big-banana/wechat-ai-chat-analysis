#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTAssistantStore.h"
static NSString *fixtureDir;
static NSUInteger passed, failed;
@interface Stage1Store : JGPTMemoryStore @end
@implementation Stage1Store
- (NSString *)directory { return fixtureDir; }
@end
@interface Stage1Assistant : JGPTAssistantStore @end
@implementation Stage1Assistant
- (NSString *)path { return [fixtureDir stringByAppendingPathComponent:@"assistant-test.json"]; }
@end
static void check(BOOL ok, NSString *label) { if (ok) passed++; else failed++; NSLog(@"%@ %@",ok?@"PASS":@"FAIL",label); }
static NSDictionary *row(NSString *account, NSString *key, NSArray *aliases, NSString *text, double t) {
  NSMutableDictionary *m=[@{@"accountID":account,@"role":@"user",@"content":text,@"timestamp":@(t)} mutableCopy];
  if (key) m[@"messageKey"]=key;
  if (aliases) m[@"messageAliases"]=aliases;
  return m;
}
int main(int argc,const char **argv) { @autoreleasepool {
  if (argc!=2) return 2;
  fixtureDir=@(argv[1]); Stage1Store *s=[Stage1Store new];
  NSDictionary *local=row(@"a",@"loc-88",nil,@"收到合同",100),*server=row(@"a",@"svr-44919",@[@"loc-88",@"svr-44919"],@"收到合同",100);
  [s logHistoryEntry:local forChat:@"c"]; [s insertHistoryEntries:@[server] for:@"c"];
  check([s historyFor:@"c"].count==1,@"N05 strong local-server alias deduplicates");
  check([s historyEntriesForMessageKeys:@[@"loc-88"] chat:@"c"].count==1 && [s historyEntriesForMessageKeys:@[@"svr-44919"] chat:@"c"].count==1,@"N05 both identities resolve");
  [s insertHistoryEntries:@[server] for:@"c"]; check([s historyFor:@"c"].count==1,@"N05 replay idempotent");
  [s insertHistoryEntries:@[row(@"a",@"svr-11",nil,@"收到",100),row(@"a",@"svr-12",nil,@"收到",100),row(@"a",@"loc-7",nil,@"收到",100)] for:@"same"];
  check([s historyFor:@"same"].count==3,@"N06 same second different IDs retained");
  [s logHistoryEntry:row(@"a",nil,nil,@"嗯",100) forChat:@"unknown"]; [s logHistoryEntry:row(@"a",nil,nil,@"嗯",101) forChat:@"unknown"];
  NSArray *unknown=[s historyFor:@"unknown"]; check(unknown.count==2 && ![unknown[0][@"messageKey"] isEqual:unknown[1][@"messageKey"]],@"N07 missing IDs distinct even same body");
  [s logHistoryEntry:row(@"a",@"loc-3",nil,@"周末值班",200) forChat:@"cross"]; [s logHistoryEntry:row(@"b",@"loc-3",nil,@"周末旅行",200) forChat:@"cross"];
  check([s historyFor:@"cross"].count==2,@"N31 account key collision preserves both records");
  [s logHistoryEntry:row(@"b",@"loc-3",nil,@"周末旅行",200) forChat:@"cross"]; check([s historyFor:@"cross"].count==2,@"N31 same account re-delivery idempotent");
  check([s historyFor:@"cross" account:@"a" includeUnbound:NO].count==1 && [[s historyFor:@"cross" account:@"b" includeUnbound:NO].firstObject[@"content"] isEqual:@"周末旅行"],@"N31 account-scoped reads separate data");
  check([s historyHasUnverifiedAccountForChat:@"cross" account:@"b"] && ![s historyHasUnverifiedAccountForChat:@"c" account:@"a"],@"N31 mixed-account external guard detectable");
  Stage1Store *reopen=[Stage1Store new]; check([reopen historyEntriesForMessageKeys:@[@"svr-44919"] chat:@"c"].count==1 && [reopen historyFor:@"unknown"].count==2,@"N05/N07 aliases and observations survive reopen");
  // Simulate persistence denial using syntactically invalid preexisting isolated file.
  NSString *mem=[fixtureDir stringByAppendingPathComponent:@"memory_items.json"];
  NSData *corrupt=[@"damaged fixture" dataUsingEncoding:NSUTF8StringEncoding]; [corrupt writeToFile:mem atomically:YES];
  Stage1Store *broken=[Stage1Store new]; JGPTMemoryItem *item=[JGPTMemoryItem new]; item.chatID=@"x";item.content=@"合成事实";item.type=JGPTMemoryTypeProfile;
  NSMutableDictionary *counts=[NSMutableDictionary dictionary]; BOOL saved=[broken applyMemoryOps:[JGPTMemoryResolver resolveCandidate:item relatedMemories:@[]] resultsOut:counts];
  check(!saved && [counts[@"added"] integerValue]==0 && [counts[@"writeFailed"] boolValue] && [broken itemsForChatID:@"x"].count==0 && [[NSData dataWithContentsOfFile:mem] isEqual:corrupt],@"N12 rollback, actual count zero, explicit failure, bytes preserved");
  Stage1Assistant *assistant=[Stage1Assistant new]; [assistant setAuthorizedChatIDs:@[@"a"] externalEndpoint:@"https://fixture.invalid"];
  NSUInteger epoch=assistant.authorizationGeneration; [assistant setAuthorizedChatIDs:@[]]; [assistant setAuthorizedChatIDs:@[@"a"] externalEndpoint:@"https://fixture.invalid"];
  check(assistant.authorizationGeneration!=epoch,@"N10 revoke and regrant invalidates old generation");
  check([assistant externalChatIDsForEndpoint:@"https://other.invalid"].count==0,@"N09 different destination excluded");
  check([assistant externalChatIDsForEndpoint:@"https://fixture.invalid" account:@"a"].count==0,@"N08 legacy unbound grant cannot authorize current account");
  [assistant setAuthorizedChatIDs:@[@"a"] externalEndpoint:@"https://fixture.invalid" account:@"acct-a"];
  check([assistant externalChatIDsForEndpoint:@"https://fixture.invalid" account:@"acct-a"].count==1 && [assistant externalChatIDsForEndpoint:@"https://fixture.invalid" account:@"acct-b"].count==0,@"N31 grant bound to account and destination");
  NSString *cid=[assistant createConversation]; [assistant appendMessage:@{@"role":@"user",@"content":@"记住我周末骑车"} toConversation:cid];
  NSString *mid=[assistant conversation:cid][@"messages"][0][@"messageId"];
  NSDictionary *personal=[assistant savePersonalMemory:@"周末骑车" identifier:nil sourceConversation:cid sourceMessage:mid];
  check([assistant hasPersonalMemorySource:personal],@"N36 personal memory has original user source");
  check([assistant deleteConversation:cid] && ![assistant hasPersonalMemorySource:personal] && [assistant personalMemories].count==1,@"N37 source deletion invalidates model evidence without deleting saved memory");
  NSLog(@"Stage1 PASS %lu FAIL %lu",passed,failed);
 } return failed?1:0; }
