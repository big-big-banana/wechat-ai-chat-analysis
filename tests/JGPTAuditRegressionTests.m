#import "JGPTWorkspaceStore.h"
#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTContextBuilder.h"
#import "JGPTContextPackage.h"
#import "JGPTSearchIndex.h"
#import "JGPTAssistantStore.h"
#import "JGPTAssistantIntelligence.h"

static NSString *fixtureDirectory;
static NSUInteger failures;
static NSUInteger checks;

@interface JGPTAuditFixtureStore : JGPTMemoryStore
@end
@implementation JGPTAuditFixtureStore
- (NSString *)directory { return fixtureDirectory; }
@end

@interface JGPTAuditAssistantStore : JGPTAssistantStore
@end
@implementation JGPTAuditAssistantStore
- (NSString *)path { return [fixtureDirectory stringByAppendingPathComponent:@"assistant-test.json"]; }
@end

// 让真实的上下文构建器和索引读同一个合成存储目录。
@implementation JGPTMemoryStore (AuditSharedFixture)
+ (instancetype)auditShared { return [JGPTAuditFixtureStore new]; }
@end

static void Check(BOOL pass, NSString *label) {
    checks++;
    if (!pass) failures++;
    NSLog(@"%@ %@", pass ? @"通过" : @"失败", label);
}

static NSDictionary *Entry(NSString *key, NSString *text, NSTimeInterval time) {
    return @{@"role": @"user", @"content": text, @"messageKey": key, @"timestamp": @(time)};
}

static JGPTMemoryItem *Item(NSString *chat, NSString *text, BOOL inference) {
    JGPTMemoryItem *item = [JGPTMemoryItem new];
    item.chatID = chat;
    item.content = text;
    item.type = JGPTMemoryTypePreference;
    item.isModelInference = inference;
    return item;
}

int main(int argc, const char *argv[]) {
    @autoreleasepool {
        if (argc != 2) return 2;
        fixtureDirectory = [@(argv[1]) stringByAppendingPathComponent:@"audit-fixture"];
        if (![NSFileManager.defaultManager createDirectoryAtPath:fixtureDirectory withIntermediateDirectories:NO attributes:nil error:nil]) return 2;
        NSString *chat = @"fixture-room@chatroom";
        JGPTAuditFixtureStore *store = [JGPTAuditFixtureStore new];
        [store logHistoryEntry:Entry(@"target", @"咖啡重复短句", 200) forChat:chat];
        [store logHistoryEntry:Entry(@"older", @"咖啡重复短句", 100) forChat:chat];
        [store logHistoryEntry:Entry(@"same-second", @"咖啡同秒后续", 200) forChat:chat];
        [store logHistoryEntry:Entry(@"future", @"咖啡后续消息", 300) forChat:chat];
        [store logHistoryEntry:Entry(@"other", @"咖啡别的群", 100) forChat:@"other-room@chatroom"];
        Check([[[store historyFor:chat] valueForKey:@"messageKey"] isEqual:@[@"older", @"target", @"same-second", @"future"]], @"迟到消息按发送时间插入，同秒保持原顺序");

        // 替换单例的类方法，只在本进程将 Builder 绑定到合成目录。
        extern void JGPTBindAuditFixture(void);
        JGPTBindAuditFixture();
        JGPTContextPackage *pkg = [JGPTContextBuilder packageForAnalysis:@"咖啡重复短句" chatID:chat messageKey:@"target" referenceTime:200 windowLines:20 tokenBudget:0 longTermMemoryMode:JGPTLongTermMemoryModeCompact];
        Check([pkg.history isEqual:@"对方：咖啡重复短句"], @"按消息标识排除当前条，保留同文旧消息；不读取其他群或目标后的聊天");
        Check(pkg.searchedResults.count == 0, @"搜索补充不能带回当前条、同秒后续或未来消息");

        JGPTMemoryNote *note = [store noteFor:chat]; note.displayName = @"合成会话";
        [store saveNote:note];
        JGPTMemoryItem *fact = Item(chat, @"喜欢喝无糖拿铁", NO);
        NSArray *ops = [JGPTMemoryResolver resolveCandidate:fact relatedMemories:@[]];
        Check([store applyMemoryOps:ops], @"写入结构化记忆");
        Check([store removeNoteFor:chat], @"删除相处笔记成功");
        JGPTAuditFixtureStore *reopened = [JGPTAuditFixtureStore new];
        Check([reopened historyFor:chat].count == 4 && [reopened itemsForChatID:chat].count == 1 && [reopened allNotes].count == 1 && ![reopened noteFor:chat].displayName.length, @"重新打开后，历史和结构化记忆仍在，只有笔记被删除");
        JGPTMemoryItem *guess = Item(chat, @"不喜欢喝无糖拿铁", YES);
        Check([[JGPTMemoryResolver resolveCandidate:guess relatedMemories:@[fact]] firstObject].op == JGPTMemoryOpAdd, @"模型推断不能把已有事实改成争议或过期");
        JGPTMemoryItem *different = Item(chat, @"喜欢喝无糖红茶", NO);
        Check([[JGPTMemoryResolver resolveCandidate:different relatedMemories:@[fact]] firstObject].op == JGPTMemoryOpAdd, @"不同偏好不能仅靠字面重叠互相替代");

        Check(![reopened deleteItem:fact.memoryId chatID:@"another-chat"], @"不能跨会话删除记忆");
        Check([reopened deleteItem:fact.memoryId chatID:chat] && [reopened historyFor:chat].count == 4 && [[JGPTAuditFixtureStore new] itemsForChatID:chat].count == 0,
              @"删除单条结构化记忆会持久化，原始消息仍然存在");
        NSString *workspacePath = [fixtureDirectory stringByAppendingPathComponent:@"assistant_workspace.json"];
        JGPTWorkspaceStore *workspace = [[JGPTWorkspaceStore alloc] initWithPath:workspacePath];
        NSDictionary *candidate = [JGPTWorkspaceStore candidateForMessage:@{@"content": @"我答应明天发方案", @"messageKey": @"same-key"} chat:@"a"];
        Check(candidate && [candidate[@"category"] isEqual:@"promise"] && ![candidate[@"confirmed"] boolValue] && [candidate[@"dueAt"] intValue] == 0 && workspace.events.count == 0,
              @"规则只生成待确认候选，不推断日期，不自动写入");
        NSArray *oneRef = @[@{@"kind": @"message", @"chatID": @"a", @"id": @"same-key"}];
        NSArray *twoRefs = [oneRef arrayByAddingObject:@{@"kind": @"message", @"chatID": @"b", @"id": @"same-key"}];
        NSDictionary *one = [workspace saveEvent:@{@"title": @"方案", @"references": oneRef} identifier:@"" removing:nil];
        NSDictionary *two = [workspace saveEvent:@{@"title": @"另一条方案"} identifier:@"" removing:nil];
        NSDictionary *merged = [workspace saveEvent:@{@"references": twoRefs} identifier:one[@"id"] removing:two[@"id"]];
        workspace = [[JGPTWorkspaceStore alloc] initWithPath:workspacePath];
        Check(merged && workspace.events.count == 1 && [[workspace event:one[@"id"]][@"references"] isEqual:twoRefs], @"事件合并后重开，保留目标标识及双方原文");
        Check([workspace setMarked:YES key:@"same-key" chat:@"a"] && [workspace isMarked:@"same-key" chat:@"a"] && ![workspace isMarked:@"same-key" chat:@"b"],
              @"同一消息标识的收藏按会话隔离");
        NSDictionary *autoMessage = @{@"content": @"我答应明天发测试方案", @"messageKey": @"auto-one", @"isOutgoing": @YES};
        Check([workspace recordAutomaticCandidate:autoMessage chat:@"a"], @"自动整理明确本人承诺只作为候选持久化");
        NSDictionary *autoEvent = [workspace.events filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"origin == 'auto-rule'"]].firstObject;
        Check(autoEvent && ![autoEvent[@"confirmed"] boolValue] && ![autoEvent[@"dueAt"] doubleValue], @"自动候选不编造时间，不自动确认");
        Check(![workspace recordAutomaticCandidate:autoMessage chat:@"a"] && ![workspace recordAutomaticCandidate:@{@"content": @"我会发测试方案吗？", @"messageKey": @"question", @"isOutgoing": @YES} chat:@"a"] && ![workspace recordAutomaticCandidate:@{@"content": @"我答应明天发测试方案", @"messageKey": @"incoming", @"isOutgoing": @NO} chat:@"a"], @"去重且排除疑问和对方承诺");
        Check([workspace deleteEvent:autoEvent[@"id"]] && ![workspace recordAutomaticCandidate:autoMessage chat:@"a"], @"撤销自动候选后不会由同一消息再次创建");
        NSDictionary *confirmedPromise = [workspace saveEvent:@{@"title": @"发测试附件", @"detail": @"我会发测试附件", @"chatID": @"a", @"category": @"promise", @"status": @"open", @"confirmed": @YES, @"references": @[]} identifier:@"" removing:nil];
        NSDictionary *doneMessage = @{@"content": @"测试附件已经发给你了", @"messageKey": @"completion-one", @"isOutgoing": @YES, @"timestamp": @(NSDate.date.timeIntervalSince1970)};
        Check([workspace recordAutomaticCandidate:doneMessage chat:@"a"] && [[workspace event:confirmedPromise[@"id"]][@"status"] isEqual:@"completed"], @"严格匹配唯一已确认本人承诺才自动完成");
        Check([workspace undoAutomaticChange:confirmedPromise[@"id"]] && [[workspace event:confirmedPromise[@"id"]][@"status"] isEqual:@"open"] && ![workspace recordAutomaticCandidate:doneMessage chat:@"a"], @"撤销自动完成并阻止重复处理同一来源");
        NSDictionary *postpone = @{@"content": @"测试附件改成明天发吧", @"messageKey": @"postpone-one", @"isOutgoing": @YES, @"timestamp": @(NSDate.date.timeIntervalSince1970)};
        Check([workspace recordAutomaticCandidate:postpone chat:@"a"] && [[workspace event:confirmedPromise[@"id"]][@"autoSuggestion"][@"kind"] isEqual:@"postpone"] && [[workspace event:confirmedPromise[@"id"]][@"status"] isEqual:@"open"], @"明确延期表达保留证据，原状态和截止日期不擅自改变");
        Check([workspace undoAutomaticChange:confirmedPromise[@"id"]], @"可以撤销延期建议");
        NSDictionary *pair = @{@"content": @"好的，晚上发你", @"messageKey": @"pair-out", @"isOutgoing": @YES, @"timestamp": @200, @"previousMessage": @{@"role": @"user", @"timestamp": @100, @"messageKey": @"pair-in", @"content": @"记得晚上把文件发给我"}};
        Check([workspace recordAutomaticCandidate:pair chat:@"a"] && [[workspace.events filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"title == '发送文件'"]].firstObject[@"references"] count] == 2, @"相邻请求与本人明确同意关联，保留两条来源而不捏造到期时间");
        NSDictionary *pairEvent = [workspace.events filteredArrayUsingPredicate:[NSPredicate predicateWithFormat:@"title == '发送文件'"]].firstObject;
        [workspace saveEvent:@{@"confirmed": @YES} identifier:pairEvent[@"id"] removing:nil];
        NSDictionary *pairDone = @{@"content": @"文件已经发给你了。", @"messageKey": @"pair-done", @"isOutgoing": @YES, @"timestamp": @(NSDate.date.timeIntervalSince1970)};
        Check([workspace recordAutomaticCandidate:pairDone chat:@"a"] && [[workspace event:pairEvent[@"id"]][@"status"] isEqual:@"completed"], @"已确认相邻承诺可依据明确完成消息自动更新");
        JGPTAuditAssistantStore *assistant = [JGPTAuditAssistantStore new];
        Check([assistant setAuthorizedChatIDs:@[@"a",@"b"]] && [assistant externalChatIDsForEndpoint:@"https://model.invalid"].count == 0, @"本地访问权不会默认开启模型资料访问");
        Check([assistant setAuthorizedChatIDs:@[@"a"] externalEndpoint:@"https://model.invalid"] && [[assistant externalChatIDsForEndpoint:@"https://model.invalid"] isEqual:@[@"a"]] && [assistant externalChatIDsForEndpoint:@"https://different.invalid"].count == 0, @"持续权限绑定指定模型接口");
        [assistant setAuthorizedChatIDs:@[@"a",@"b"]];
        Check([[assistant externalChatIDsForEndpoint:@"https://model.invalid"] isEqual:@[@"a"]], @"新增本地会话不会扩大外发范围");
        NSString *assistantCID = [assistant createConversationWithEntryChat:@"a"];
        [assistant appendMessage:@{@"role":@"user",@"content":@"你好",@"contextChatIDs":@[]} toConversation:assistantCID];
        [assistant appendMessage:@{@"role":@"assistant",@"content":@"历史项目内容",@"contextChatIDs":@[@"a"]} toConversation:assistantCID];
        NSArray *history = [assistant conversation:assistantCID][@"messages"];
        Check([JGPTAssistantIntelligence history:history allowed:[NSSet setWithObject:@"a"] includeScoped:YES].count == 2 && [JGPTAssistantIntelligence history:history allowed:[NSSet setWithObject:@"a"] includeScoped:NO].count == 1, @"相关问题可以续聊授权上下文，普通问题不回传微信回复");
        [assistant setAuthorizedChatIDs:@[@"b"]];
        Check([assistant externalChatIDsForEndpoint:@"https://model.invalid"].count == 0 && [JGPTAssistantIntelligence history:history allowed:[NSSet setWithObject:@"b"] includeScoped:YES].count == 1, @"撤权即停止历史微信上下文回传");
        Check([[[JGPTAuditAssistantStore new] conversation:assistantCID][@"entryChatID"] isEqual:@"a"], @"旧对话重开只绑定原先的会话环境");
        Check([[JGPTAssistantIntelligence scopeForEntryChat:@"a" external:@[@"a",@"b"]] isEqual:@[@"a"]] && [JGPTAssistantIntelligence scopeForEntryChat:@"unknown" external:@[@"a",@"b"]].count == 0 && [[JGPTAssistantIntelligence scopeForEntryChat:nil external:@[@"a",@"b"]] isEqual:@[@"a",@"b"]], @"联系人入口强制单会话范围，未知联系人不回退全局");
        Check([JGPTAssistantIntelligence conversation:@{@"entryChatID":@"a"} matchesEntryChat:@"a"] && ![JGPTAssistantIntelligence conversation:@{@"entryChatID":@"a"} matchesEntryChat:@"b"] && ![JGPTAssistantIntelligence conversation:@{@"entryChatID":@""} matchesEntryChat:@"a"], @"历史助手对话按入口隔离");
        NSDictionary *plan = [JGPTAssistantIntelligence planFromText:@"{\"tools\":[\"recent\",\"search\",\"send_wechat\"],\"scope\":\"current\",\"queries\":[\"项目\"]}" question:@"之前怎么说的"];
        Check([plan[@"tools"] isEqual:@[@"recent",@"search"]] && [plan[@"scope"] isEqual:@"current"], @"模型只能调用白名单能力，非法外部操作被忽略");
        Check(![[JGPTAssistantIntelligence planFromText:@"非 JSON" question:@"讲一个笑话"][@"valid"] boolValue], @"模型规划失败可安全回退普通对话");
        NSString *taskPlan = @"{\"tools\":[],\"action\":{\"kind\":\"create_task\",\"explicit\":true,\"quote\":\"明天发文件\",\"title\":\"发文件\",\"dueExpression\":\"明天\"}}";
        Check([JGPTAssistantIntelligence planFromText:taskPlan question:@"帮我记一下明天发文件"][@"action"] != nil && [JGPTAssistantIntelligence planFromText:taskPlan question:@"分析这件事"][@"action"] == nil, @"操作必须引用当前用户实际指令");
        Check([[JGPTAssistantIntelligence citationsInAnswer:@"见[资料2]、[资料9]、[资料2]" evidence:@[@{@"text":@"甲"},@{@"text":@"乙"}]] isEqual:@[@{@"text":@"乙"}]], @"只建立有效编号引用并去重");
        NSDictionary *personal = [assistant savePersonalMemory:@"项目在设计中" identifier:nil sourceConversation:assistantCID sourceMessage:@"m1"];
        [assistant savePersonalMemory:@"项目进入测试" identifier:personal[@"id"] sourceConversation:assistantCID sourceMessage:@"m2"];
        NSDictionary *reopenedPersonal = [[JGPTAuditAssistantStore new] personalMemories].firstObject;
        Check([reopenedPersonal[@"text"] isEqual:@"项目进入测试"] && [reopenedPersonal[@"revisions"] count] == 1, @"个人记忆更新保留历史变化，重启后仍可读取");
        NSDictionary *actionEvent = [workspace applyAssistantEvent:@{@"title":@"独立任务",@"status":@"open",@"confirmed":@YES} identifier:nil operationID:@"op-1"];
        NSDictionary *again = [workspace applyAssistantEvent:@{@"title":@"重复任务"} identifier:nil operationID:@"op-1"];
        Check([actionEvent[@"id"] isEqual:again[@"id"]], @"同一助手操作重试不重复创建任务");
        [workspace applyAssistantEvent:@{@"status":@"completed"} identifier:actionEvent[@"id"] operationID:@"op-2"];
        Check([workspace undoAutomaticChange:actionEvent[@"id"]] && [[workspace event:actionEvent[@"id"]][@"status"] isEqual:@"open"], @"助手任务状态变更可撤销");
        Check([workspace hasAutomaticSource:@"pair-out" chat:@"a"], @"自动候选处理标识持久保留，语义整理不会复活已处理消息");
        NSDictionary *beforeChange = [workspace event:actionEvent[@"id"]];
        [workspace saveEvent:@{@"title":@"用户编辑后的任务"} identifier:actionEvent[@"id"] removing:nil];
        Check(![workspace applyAssistantEvent:@{@"expectedUpdatedAt":beforeChange[@"updatedAt"],@"status":@"completed"} identifier:actionEvent[@"id"] operationID:@"stale-op"], @"旧模型结果不能覆盖用户的新编辑");
        Check([assistant saveActionReceipt:@{@"message":@"已保存",@"item":@{@"ref":@{@"kind":@"event",@"id":actionEvent[@"id"]},@"text":@"无需重复存储的敏感文本",@"sourceChatIDs":@[]}} messageID:@"test-receipt" conversationID:assistantCID] && ![[assistant actionReceipt:@"test-receipt"][@"item"] objectForKey:@"text"], @"操作回执允许重试追溯，不重复持久化证据全文");
        NSData *badWorkspace = [@"damaged" dataUsingEncoding:NSUTF8StringEncoding];
        Check([badWorkspace writeToFile:workspacePath atomically:YES], @"构造工作台损坏文件");
        workspace = [[JGPTWorkspaceStore alloc] initWithPath:workspacePath];
        Check(![workspace setMarked:YES key:@"another" chat:@"a"] && [[NSData dataWithContentsOfFile:workspacePath] isEqual:badWorkspace], @"损坏工作台不会被新写入覆盖");

        NSString *historyPath = [fixtureDirectory stringByAppendingPathComponent:@"history.json"];
        NSString *legacyStage = [historyPath stringByAppendingPathExtension:@"tmp"];
        Check([NSFileManager.defaultManager moveItemAtPath:historyPath toPath:legacyStage error:nil], @"构造旧版中断状态");
        Check([[JGPTAuditFixtureStore new] historyFor:chat].count == 4, @"正式历史缺失时能从旧临时文件读取");
        NSData *corrupt = [@"不可覆盖的原始数据" dataUsingEncoding:NSUTF8StringEncoding];
        Check([corrupt writeToFile:historyPath atomically:YES], @"构造历史损坏状态");
        JGPTAuditFixtureStore *corruptStore = [JGPTAuditFixtureStore new];
        [corruptStore logHistoryEntry:Entry(@"new", @"不能覆盖原文件", 400) forChat:chat];
        Check([[NSData dataWithContentsOfFile:historyPath] isEqual:corrupt], @"坏文件存在时，新消息不会覆盖原文件");

        NSDictionary *derived = @{@"role": @"assistant", @"contextChatIDs": @[@"allowed", @"revoked"]};
        Check([JGPTAssistantStore canReplayMessage:derived authorized:[NSSet setWithArray:@[@"allowed", @"revoked"]]], @"所有来源仍授权时可回传旧回复");
        Check(![JGPTAssistantStore canReplayMessage:derived authorized:[NSSet setWithObject:@"allowed"]], @"任一来源撤权即停止回传派生回复");
        Check(![JGPTAssistantStore canReplayMessage:@{@"role": @"assistant"} authorized:[NSSet set]], @"旧回复来源未知时不外发");
        Check([JGPTAssistantStore canReplayMessage:@{@"role": @"assistant", @"contextChatIDs": @[]} authorized:[NSSet set]], @"无微信来源的助手对话仍可续聊");
    }
    NSLog(@"复核结果：%lu 项通过，%lu 项失败", (unsigned long)(checks - failures), (unsigned long)failures);
    return failures ? 1 : 0;
}

#import <objc/runtime.h>
void JGPTBindAuditFixture(void) {
    method_exchangeImplementations(class_getClassMethod(JGPTMemoryStore.class, @selector(shared)), class_getClassMethod(JGPTMemoryStore.class, @selector(auditShared)));
}
