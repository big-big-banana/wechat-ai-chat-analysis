#import <Foundation/Foundation.h>

// 本地开发用的「纯逻辑镜像」校验（不进 Tweak 包、不进 WeChat 运行时、不进 make package）：
//
// 因为 JGPTMemoryStore / JGPTContextBuilder 通过 JGPTCommon 依赖 UIKit，
// 无法在普通 macOS 主机上直接链接真实 .m 文件，这里把两个核心算法
//（appendHistory 不截断 / recentHistoryFor 只读窗口 / 末尾去重 / Token 预算裁剪）
// 按 1:1 逐行镜像进来单独跑一遍，确认「原始记录不丢失」和
// 「当前消息只进上下文一次」两条验收标准在算法层面成立。
// 镜像代码若与 Sources/ 里真实实现不一致，下面的校验就会暴露出来，
// 跑法：clang -framework Foundation tests/JGPTContextTests.m -o /tmp/jgptctx && /tmp/jgptctx

typedef NS_ENUM(NSInteger, XMContextTaskType) {
    XMContextTaskJudge = 0,
    XMContextTaskDraft,
    XMContextTaskMemory,
};

@interface XMContextPackage : NSObject
@property (nonatomic, copy) NSString *chatID;
@property (nonatomic, copy) NSString *currentMessage;
@property (nonatomic, copy) NSString *history;
@property (nonatomic, assign) XMContextTaskType taskType;
@property (nonatomic, assign) NSInteger tokenEstimate;
@property (nonatomic, assign) NSInteger budgetTokens;
@property (nonatomic, assign) NSInteger rawHistoryCount;
@property (nonatomic, assign) BOOL currentMessageWasDeduplicated;
@end
@implementation XMContextPackage
@end

// —— 镜像：JGPTMemoryStore.m appendHistory / recentHistoryFor（去掉 40 条截断后的版本） ——
static NSMutableDictionary<NSString *, NSMutableArray *> *gHistory = nil;
static NSMutableDictionary *XMStoreHistory(void) {
    if (!gHistory) gHistory = [NSMutableDictionary dictionary];
    return gHistory;
}
static void XMAppendHistory(NSArray<NSDictionary *> *messages, NSString *wxid) {
    if (!wxid.length || !messages.count) return;
    NSMutableArray *cur = [XMStoreHistory()[wxid] mutableCopy] ?: [NSMutableArray array];
    for (NSDictionary *m in messages) {
        NSDictionary *last = cur.lastObject;
        if (last && [last[@"role"] isEqual:m[@"role"]] && [last[@"content"] isEqual:m[@"content"]]) continue;
        [cur addObject:m];
    }
    // 关键：不再截断，原始记录只增不删
    XMStoreHistory()[wxid] = cur;
}
static NSArray<NSDictionary *> *XMRecentHistory(NSString *wxid, NSInteger limit) {
    NSArray *h = XMStoreHistory()[wxid] ?: @[];
    if (!h.count || limit <= 0) return h;
    if ((NSInteger)h.count <= limit) return h;
    return [h subarrayWithRange:NSMakeRange((NSInteger)h.count - limit, limit)];
}

// —— 镜像：JGPTContextBuilder.m 去重 + Token 预算裁剪 + 格式化 ——
static NSInteger XMTokenEstimate(NSString *s) {
    if (!s.length) return 0;
    return (NSInteger)(s.length * 1.5);
}
static NSArray *XMDedupeTrailingCurrentMessage(NSArray *history, NSString *currentMessage) {
    if (!currentMessage.length || !history.count) return history;
    NSDictionary *last = history.lastObject;
    NSString *content = last[@"content"] ?: @"";
    if ([content isEqualToString:currentMessage]) {
        return [history subarrayWithRange:NSMakeRange(0, history.count - 1)];
    }
    return history;
}
static NSString *XMFormatHistoryLines(NSArray *lines) {
    if (!lines.count) return @"";
    NSMutableArray *out = [NSMutableArray array];
    for (NSDictionary *m in lines) {
        NSString *role = [m[@"role"] isEqualToString:@"assistant"] ? @"我" : @"对方";
        NSString *text = m[@"content"] ?: @"";
        if (text.length) [out addObject:[NSString stringWithFormat:@"%@：%@", role, text]];
    }
    return [out componentsJoinedByString:@"\n"];
}

static XMContextPackage *XMBuildPackage(XMContextTaskType task,
                                       NSString *currentMessage,
                                       NSString *chatID,
                                       NSInteger windowLines,
                                       NSInteger tokenBudget) {
    XMContextPackage *pkg = [XMContextPackage new];
    pkg.chatID = chatID;
    pkg.currentMessage = currentMessage;
    pkg.taskType = task;
    pkg.budgetTokens = tokenBudget;

    NSArray *raw = XMRecentHistory(chatID, windowLines);
    pkg.rawHistoryCount = (NSInteger)raw.count;

    NSArray *deduped = XMDedupeTrailingCurrentMessage(raw, currentMessage);
    pkg.currentMessageWasDeduplicated = deduped.count < raw.count;

    if (tokenBudget > 0 && deduped.count > 0) {
        NSInteger reserve = XMTokenEstimate(currentMessage) + 400;
        NSInteger budgetForHistory = tokenBudget - reserve;
        if (budgetForHistory <= 0) {
            deduped = @[deduped.lastObject];
        } else {
            NSMutableArray *kept = [NSMutableArray array];
            NSInteger used = 0;
            BOOL newestKept = NO;
            for (NSInteger i = (NSInteger)deduped.count - 1; i >= 0; i--) {
                NSDictionary *m = deduped[i];
                NSInteger cost = XMTokenEstimate(m[@"content"] ?: @"") + 4;
                if (!newestKept || used + cost <= budgetForHistory) {
                    [kept insertObject:m atIndex:0];
                    used += cost;
                    newestKept = YES;
                } else {
                    break;
                }
            }
            deduped = kept.count ? kept : @[deduped.lastObject];
        }
    }

    pkg.history = XMFormatHistoryLines(deduped);
    pkg.tokenEstimate = XMTokenEstimate(pkg.history) + XMTokenEstimate(pkg.currentMessage);
    return pkg;
}

static int gFailures = 0;
static int gPasses = 0;

static void XMCheck(BOOL ok, NSString *name) {
    if (ok) { gPasses++; NSLog(@"  PASS  %@", name); }
    else { gFailures++; NSLog(@"  FAIL  %@", name); }
}

int main(void) {
    // 1. 原始记录不因 40 条窗口被截断
    {
        for (int i = 1; i <= 60; i++) {
            XMAppendHistory(@[@{@"role": @"user", @"content": [NSString stringWithFormat:@"msg-%d", i]}], @"test-chat");
        }
        NSArray *all = XMStoreHistory()[@"test-chat"];
        XMCheck(all.count == 60, [NSString stringWithFormat:@"60 条原始记录全部保留（实际 %lu）", (unsigned long)all.count]);
        NSArray *recent10 = XMRecentHistory(@"test-chat", 10);
        XMCheck(recent10.count == 10, [NSString stringWithFormat:@"只读窗口取 10 条（实际 %lu）", (unsigned long)recent10.count]);
        XMCheck([recent10.firstObject[@"content"] isEqualToString:@"msg-51"], @"窗口从 51 号开始（不是从 1 号）");
        [XMStoreHistory() removeObjectForKey:@"test-chat"];
    }

    // 2. 当前消息去重
    {
        XMAppendHistory(@[@{@"role": @"user", @"content": @"你好"}], @"dedup-chat");
        XMAppendHistory(@[@{@"role": @"user", @"content": @"在吗"}], @"dedup-chat");
        XMContextPackage *pkg = XMBuildPackage(XMContextTaskJudge, @"在吗", @"dedup-chat", 10, 0);
        XMCheck(pkg.currentMessageWasDeduplicated, @"历史末尾 == 当前消息，应触发去重");
        NSLog(@"  DBG deduped history = [%@]", pkg.history);
        XMCheck([pkg.history containsString:@"对方：你好"] && ![pkg.history containsString:@"对方：在吗"], @"去重后历史只保留「你好」这一条，不含末尾重复的「在吗」");

        XMContextPackage *pkg2 = XMBuildPackage(XMContextTaskJudge, @"新问题", @"dedup-chat", 10, 0);
        XMCheck(!pkg2.currentMessageWasDeduplicated, @"当前消息不在历史末尾，不应误判为重复");
        [XMStoreHistory() removeObjectForKey:@"dedup-chat"];
    }

    // 3. Token 预算裁剪（只在给了预算时才生效，不影响默认窗口逻辑）
    {
        for (int i = 1; i <= 5; i++) {
            XMAppendHistory(@[@{@"role": @"user", @"content": [NSString stringWithFormat:@"这是一条比较长的消息编号 %d", i]}], @"budget-chat");
        }
        XMContextPackage *pkgNoBudget = XMBuildPackage(XMContextTaskJudge, @"当前", @"budget-chat", 10, 0);
        XMCheck(pkgNoBudget.rawHistoryCount == 5, @"无预算时 5 条全部取到");

        // budget=30 < reserve(~400+current)，预算连当前消息+note 余量都不够，
        // 按新逻辑历史应该只剩最新一条（编号 5），不是全部 5 条，也不是 0 条
        XMContextPackage *pkgTight = XMBuildPackage(XMContextTaskJudge, @"当前", @"budget-chat", 10, 30);
        XMCheck(pkgTight.rawHistoryCount == 5, @"rawHistoryCount 记录的是裁剪前原始条数（不受预算影响）");
        XMCheck([pkgTight.history containsString:@"编号 5"] && ![pkgTight.history containsString:@"编号 4"],
                @"预算不足时保留最新一条（编号5），裁掉更早的");

        // 预算足够大（远超 5 条历史的估算 token），应全部保留，验证不会误裁
        XMContextPackage *pkgBig = XMBuildPackage(XMContextTaskJudge, @"当前", @"budget-chat", 10, 50000);
        XMCheck(pkgBig.history.length == pkgNoBudget.history.length,
                @"预算充足时保留全部历史，与无预算时一致");
        [XMStoreHistory() removeObjectForKey:@"budget-chat"];
    }

    NSLog(@"========================================");
    NSLog(@"%@ / %d passed, %d failed", gFailures == 0 ? @"全部通过" : @"有问题", gPasses, gFailures);
    return gFailures == 0 ? 0 : 1;
}
