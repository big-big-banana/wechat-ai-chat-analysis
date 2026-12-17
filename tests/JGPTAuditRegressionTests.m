#import "JGPTWorkspaceStore.h"
#import <Foundation/Foundation.h>
#import "JGPTMemoryStore.h"
#import "JGPTMemoryResolver.h"
#import "JGPTContextBuilder.h"
#import "JGPTContextPackage.h"
#import "JGPTSearchIndex.h"
#import "JGPTAssistantStore.h"

static NSString *fixtureDirectory;
static NSUInteger failures;
static NSUInteger checks;

@interface JGPTAuditFixtureStore : JGPTMemoryStore
@end
@implementation JGPTAuditFixtureStore
- (NSString *)directory { return fixtureDirectory; }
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
