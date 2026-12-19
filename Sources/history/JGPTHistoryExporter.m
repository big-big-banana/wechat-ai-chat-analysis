#import "JGPTHistoryExporter.h"
#import "JGPTWeChat.h"
#import "JGPTMemoryStore.h"
#import "JGPTCommon.h"
#import <objc/message.h>
#import "JGPTTimeSemantics.h"
#import "JGPTQueryUnderstanding.h"
#import "JGPTSearchIndex.h"
#import <objc/runtime.h>
#import "JGPTProbe.h"

// 每批条数（审计建议 200 起，超限再降）
static const NSInteger kBatchLimit = 200;
// 批间隔（秒）：CMessageMgr 线程敏感（内部 m_bCheckQueue / m_dicSentFailMsg），
// 与微信自身读路径错开，避免抢锁
static const NSTimeInterval kBatchInterval = 0.35;
// 单会话安全上限：50 批 × 200 = 1 万条后停手，UI 上可「续传」，避免意外全量
static const NSInteger kMaxBatches = 50;
// 游标推进硬保护：若连续 N 批「上界没变且 out 参数也没回填」，判定为
// 「该 selector 不回填 lastEndTime/lastLocalID」或「数据没推进」，立即停手，
// 防止 out 参数恒 0 导致 cursorT 一路回退到 floor 卡几分钟看似没反应。
static const NSInteger kStallBatches = 3;

// 分页底层读取（2.10.4）：GetMsgByCreateTime:FromID:FromCreateTime:Limit:LeftCount:
// 签名 OBJ(OBJ chat, I fromID, I fromCreateTime, i limit, PTR(I) leftCount)。
// 语义：取「CreateTime < fromCreateTime」之前（更老）的最近 limit 条 → 用于向前翻页。
// 没有 lastEndTime/lastLocalID 出参歧义；翻页锚点由调用方从返回 wrap 读最小 timestamp 自算。
// 整段包 @try/@catch：CMessageMgr 线程敏感，objc_msgSend 打过去可能抛，抛了如实返回 @[]。
static NSArray *XMPagedBatch(id mgr, SEL sel, NSString *chat,
                             int32_t anchorT, int32_t limit, int32_t *outLeftCount) {
    if (!mgr || ![mgr respondsToSelector:sel]) return nil;
    int32_t left = 0;
    if (outLeftCount) *outLeftCount = 0;
    @try {
        id batch = ((id (*)(id, SEL, id, int32_t, int32_t, int32_t, int32_t *))objc_msgSend)(
            mgr, sel, chat, 0 /*fromID*/, anchorT, (int32_t)limit, outLeftCount ? outLeftCount : &left);
        if ([batch isKindOfClass:[NSArray class]]) return batch;
        if ([batch isKindOfClass:[NSDictionary class]]) {
            // 个别版本可能返回字典包，做一次宽容解包
            id list = batch[@"list"] ?: batch[@"messages"] ?: batch[@"msgs"];
            if ([list isKindOfClass:[NSArray class]]) return list;
        }
    } @catch (__unused NSException *e) {
        JGPTLog(@"[历史导出] GetMsgByCreateTime 调用抛异常，按取不到处理 chat=%@ anchor=%d", chat, anchorT);
    }
    return nil;
}

// 从一批 wrap 里读最小 timestamp（这批最老一条），作为下一次向前翻页的锚点。
// 读不到（无 timestamp）时返回 0，调用方据此回退 1 秒兜底，避免死循环。
static int32_t XMMinTimestamp(NSArray *batch, JGPTWeChat *wx) {
    int32_t minT = 0;
    for (id wrap in batch) {
        if (![wrap isKindOfClass:[NSObject class]]) continue;
        NSDictionary *entry = [wx historyLogEntryFor:wrap];
        int32_t t = (int32_t)JGPTDouble(entry[@"timestamp"]);
        if (t > 0 && (minT == 0 || t < minT)) minT = t;
    }
    return minT;
}

// 只读取会话最新消息时间（取「起点」用）：GetLastMsgCreateTime: -> I
static int32_t XMLastCreateTime(id mgr, NSString *chat) {
    SEL sel = NSSelectorFromString(@"GetLastMsgCreateTime:");
    if (!mgr || ![mgr respondsToSelector:sel]) return 0;
    @try {
        return ((int32_t (*)(id, SEL, id))objc_msgSend)(mgr, sel, chat);
    } @catch (__unused NSException *e) {
        return 0;
    }
}

@implementation JGPTHistoryExporter

+ (SEL)cursorSelector {
    // 2.10.4：改用「取之前 N 条」的 GetMsgByCreateTime:FromID:FromCreateTime:Limit:LeftCount:。
    // 它没有 lastEndTime/lastLocalID 出参（出参歧义曾让老历史翻不到），翻页锚点改由
    // 调用方自己从返回 wrap 里读最小 timestamp 推进，游标完全握在自己手里。
    return NSSelectorFromString(@"GetMsgByCreateTime:FromID:FromCreateTime:Limit:LeftCount:");
}

// 旧的双游标 selector 保留备用（诊断用）
+ (SEL)legacyCursorSelector {
    return NSSelectorFromString(@"GetMsgLocalID:from:to:limit:lastEndTime:lastLocalID:");
}

+ (NSInteger)storedCountFor:(NSString *)chat {
    if (!chat.length) return 0;
    return [[JGPTMemoryStore shared] historyFor:chat].count;
}

// 取会话在库里的最新时间戳（断点续传用：从「库里最新」往前翻，避免重复拉已入库区间）
static int32_t XMLastStoredTimeFor(NSString *chat) {
    NSArray *h = [[JGPTMemoryStore shared] historyFor:chat];
    int32_t newest = 0;
    for (NSDictionary *e in h) {
        int32_t t = (int32_t)JGPTDouble(e[@"timestamp"]);
        if (t > newest) newest = t;
    }
    return newest;
}

// 运行日志：把每次拉取的结果落盘（export_run.json），不依赖 UI 是否还活着。
// 这样「开始拉…」冒出来了但完成 toast 被吞（比如中途切走设置页 weakSelf 变 nil）时，
// 也能事后查到底拉了多少条、为什么停（finished / 去重数）。
static NSString * const kExportRunFile = @"export_run.json";
static void XMLogExportRun(NSString *chat, NSInteger inserted, NSInteger skipped,
                           NSInteger totalFetched, BOOL finished, int32_t oldestTime) {
    @try {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:kExportRunFile];
        NSMutableArray *arr = [NSMutableArray array];
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (old.length) {
            id parsed = [NSJSONSerialization JSONObjectWithData:old options:0 error:nil];
            if ([parsed isKindOfClass:[NSArray class]]) [arr setArray:parsed];
        }
        [arr insertObject:@{
            @"chat": chat ?: @"",
            @"ts": @((long)[[NSDate date] timeIntervalSince1970]),
            @"inserted": @(inserted),
            @"skipped": @(skipped),
            @"fetched": @(totalFetched),
            @"finished": finished ? @1 : @0,
            @"oldest": @(oldestTime),
        } atIndex:0];
        if (arr.count > 200) [arr setArray:[arr subarrayWithRange:NSMakeRange(0, 200)]];
        NSData *out = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
        [out writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// completion 的统一触发：保证任何路径（正常 / 异常 / 早退）都回到主线程跑一次，
// UI 的「拉取完成 / 已拉 Y 条」toast 才不会被吞；同时把结果落盘到 export_run.json。
static void XMFini(JGPTExporterFinish completion, NSString *chat,
                   NSInteger inserted, NSInteger skipped, NSInteger totalFetched, BOOL finished, int32_t oldestTime) {
    XMLogExportRun(chat, inserted, skipped, totalFetched, finished, oldestTime);
    if (!completion) return;
    dispatch_async(dispatch_get_main_queue(), ^{
        completion(chat, inserted, skipped, totalFetched, finished, NO);
    });
}

+ (void)exportChat:(NSString *)chat
        fromTime:(NSTimeInterval)fromTime
         toTime:(NSTimeInterval)toTime
        progress:(JGPTExporterBatch)batchBlock
      completion:(JGPTExporterFinish)completion {
    [self exportChat:chat fromTime:fromTime toTime:toTime guard:nil progress:batchBlock completion:completion];
}
+ (void)exportChat:(NSString *)chat fromTime:(NSTimeInterval)fromTime toTime:(NSTimeInterval)toTime guard:(BOOL (^)(void))guard progress:(JGPTExporterBatch)batchBlock completion:(JGPTExporterFinish)completion {
    if (!chat.length || (guard && !guard())) {
        XMFini(completion, chat, 0, 0, 0, guard ? NO : YES, 0);
        return;
    }
    JGPTWeChat *wx = [JGPTWeChat shared];
    id mgr = [wx msgMgr];
    SEL sel = [self cursorSelector];

    // 缺少历史读取接口时，自动接入报告未完成，旧手动入口保留原返回契约。
    if (!mgr || ![mgr respondsToSelector:sel]) {
        if (batchBlock) batchBlock(chat, @[], 0, 0);
        XMFini(completion, chat, 0, 0, 0, guard ? NO : YES, 0);
        return;
    }

    // 锚点：没给到点就用会话最新消息时间
    if (guard && toTime <= 0 && ![mgr respondsToSelector:NSSelectorFromString(@"GetLastMsgCreateTime:")]) { XMFini(completion, chat,0,0,0,NO,0); return; }
    int32_t anchor = (toTime > 0) ? (int32_t)toTime : XMLastCreateTime(mgr, chat);
    if (anchor <= 0) {
        XMFini(completion, chat, 0, 0, 0, YES, 0);
        return;
    }
    int32_t floor = (int32_t)fromTime; // 0 = 不限制下沿（翻到底为止）

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        @try {
            [self runPagedExport:chat mgr:mgr sel:sel anchor:anchor floor:floor guard:guard
                       progress:batchBlock completion:completion];
        } @catch (__unused NSException *e) {
            // 后台串行循环里任何未捕获异常都兜住，保证 completion 一定触发（不卡死 UI）
            JGPTLog(@"[历史导出] 后台循环异常（chat=%@），走异常完成路径", chat);
            XMFini(completion, chat, 0, 0, 0, guard ? NO : YES, 0);
        }
    });
}

+ (void)exportAllOfChat:(NSString *)chat
               progress:(JGPTExporterBatch)batchBlock
             completion:(JGPTExporterFinish)completion {
    [self exportChat:chat fromTime:0 toTime:0 progress:batchBlock completion:completion];
}

// 第三阶段 3.1/3.2：续传——从库里已存历史的最新时间往前翻（避免重复拉已入库区间）。
// 若库里还没有该会话历史，等价于 exportAllOfChat:。
+ (void)resumeExportOfChat:(NSString *)chat
                 progress:(JGPTExporterBatch)batchBlock
               completion:(JGPTExporterFinish)completion {
    int32_t resumeT = XMLastStoredTimeFor(chat);
    if (resumeT <= 0) {
        [self exportAllOfChat:chat progress:batchBlock completion:completion];
        return;
    }
    // 下沿 = 库里最新时间（再往前翻），上沿 = 0（不限制上沿 = 用会话最新消息时间做锚）
    [self exportChat:chat fromTime:resumeT toTime:0 progress:batchBlock completion:completion];
}

+ (void)runPagedExport:(NSString *)chat
                   mgr:(id)mgr
                   sel:(SEL)sel
                 anchor:(int32_t)anchor
                  floor:(int32_t)floor
                  guard:(BOOL (^)(void))guard
               progress:(JGPTExporterBatch)batchBlock
             completion:(JGPTExporterFinish)completion {
    JGPTWeChat *wx = [JGPTWeChat shared];
    JGPTMemoryStore *store = [JGPTMemoryStore shared];

    int32_t cursorT = anchor;      // 当前批的「上界」（取 ≤ cursorT 的最新 limit 条）
    NSInteger batches = 0, totalFetched = 0, totalInserted = 0;
    BOOL reachedBottom = NO;
    NSInteger stall = 0;          // 连续「没推进」的批数，超阈值就停，防死循环

    while (batches < kMaxBatches) {
        if (guard && !guard()) break;
        int32_t leftCount = 0;
        // 取「CreateTime < cursorT」之前（更老）的最近 kBatchLimit 条
        NSArray *batch = XMPagedBatch(mgr, sel, chat, cursorT, (int32_t)kBatchLimit, &leftCount);
        batches += 1;
        totalFetched += (NSInteger)batch.count;
        if (!batch) { reachedBottom = guard ? NO : YES; break; }
        if (!batch.count) { reachedBottom = YES; break; }
        // 返回数 < limit：已经是该区间末尾了（翻到底了）
        if ((NSInteger)batch.count < (NSInteger)kBatchLimit) reachedBottom = YES;

        // 一批转成 history entry（复用 historyLogEntryFor:，含 messageKey / timestamp；
        // 入库走 insertHistoryEntries:for: 的有序插入 + messageKey 去重）
        NSMutableArray *entries = [NSMutableArray array];
        @try {
            for (id wrap in batch) {
                if (![wrap isKindOfClass:[NSObject class]]) continue;
                NSDictionary *entry = [wx historyLogEntryFor:wrap];
                if (entry.count) [entries addObject:entry];
            }
        } @catch (__unused NSException *e) {
            JGPTLog(@"[历史导出] 转换 entry 时异常，跳过坏项 chat=%@ 批=%ld", chat, (long)batches);
        }
        if (guard && !guard()) break;
        NSInteger inserted = [store insertHistoryEntries:entries for:chat];
        totalInserted += inserted;
        if (batchBlock) batchBlock(chat, entries, (NSInteger)batch.count, inserted);

        // 游标推进：锚点 = 本批里我读到的最小 timestamp（这批最老一条），
        // 不依赖微信 lastEndTime 出参语义。同秒多消息靠入库 messageKey 去重兜底。
        int32_t minT = XMMinTimestamp(batch, wx);
        int32_t prevCursor = cursorT;
        if (minT > 0 && minT < cursorT) {
            cursorT = minT;            // 正常推进到本批最老
            stall = 0;
        } else {
            // 本批没读到时间戳（旧数据全 0）→ 回退 1 秒避免原地打转（去重兜底），累计 3 次停手
            cursorT = prevCursor - 1;
            stall += 1;
        }
        if (stall >= kStallBatches) {
            // 连续 3 批都读不到时间戳 → 到底了或数据没时间戳，停手（老数据已在库，去重兜底）
            reachedBottom = YES;
            break;
        }
        if (reachedBottom) break;
        if (cursorT <= floor) break;

        // 批间隔限流（纯后台 usleep，不碰主线程）
        usleep((useconds_t)(kBatchInterval * 1000000));
    }

    NSInteger totalSkipped = totalFetched - totalInserted;
    if (totalSkipped < 0) totalSkipped = 0;
    BOOL finished = (reachedBottom || cursorT <= floor) && (!guard || guard());
    XMFini(completion, chat, totalInserted, totalSkipped, totalFetched, finished, cursorT);
}

+ (NSString *)diagText {
    NSMutableString *out = [NSMutableString string];
    JGPTWeChat *wx = [JGPTWeChat shared];
    [out appendFormat:@"══ 历史导出诊断 %@ ══\n", [self versionTag]];

    // 1) 会话已存历史条数
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSArray *all = [store allNotes];
    NSMutableArray *histLines = [NSMutableArray array];
    for (JGPTMemoryNote *n in all) {
        NSInteger cnt = [self storedCountFor:n.wxid];
        if (cnt > 0) {
            NSString *disp = [wx displayNameFor:n.wxid] ?: n.wxid;
            [histLines addObject:[NSString stringWithFormat:@"  %@ (%@): %ld 条",
                                  disp, n.wxid, (long)cnt]];
        }
    }
    [out appendFormat:@"[各会话已存历史]\n"];
    if (histLines.count) [out appendFormat:@"%@\n", [histLines componentsJoinedByString:@"\n"]];
    else [out appendString:@"  （无：还没导入/拉取过任何会话）\n"];

    // 2) 运行记录 export_run.json（每次拉取的 fetched/inserted/skipped/finished）
    [out appendString:@"\n[导出运行记录 export_run.json]\n"];
    NSString *runDir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    NSData *runData = [NSData dataWithContentsOfFile:[runDir stringByAppendingPathComponent:kExportRunFile]];
    id runArr = runData ? [NSJSONSerialization JSONObjectWithData:runData options:0 error:nil] : nil;
    if ([runArr isKindOfClass:[NSArray class]] && [(NSArray *)runArr count]) {
        NSArray *arr = (NSArray *)runArr;
        // 最多列最近 20 条，避免太长
        NSRange rg = arr.count > 20 ? NSMakeRange(arr.count - 20, 20) : NSMakeRange(0, arr.count);
        for (NSInteger i = arr.count - 1; i >= 0 && i >= rg.location; i--) {
            NSDictionary *r = arr[i];
            [out appendFormat:@"  %@ %@ 拉=%@ 入=%@ 去=%@ 翻完=%@ 最老=%@\n",
             @"·",
             [self fmtTs:[r[@"ts"] doubleValue]],
             [r[@"fetched"] description] ?: @"?", [r[@"inserted"] description] ?: @"?",
             [r[@"skipped"] description] ?: @"?", ([r[@"finished"] intValue] ? @"是" : @"否"),
             [self fmtTs:[r[@"oldest"] doubleValue]]];
        }
    } else {
        [out appendString:@"  （无记录：还没跑过导出）\n"];
    }

    // 3) 回填运行记录 memory_backfill_run.json（判断"添加0/极快"：候选数/耗时/分类型）
    [out appendString:@"\n[回填运行记录 memory_backfill_run.json]\n"];
    NSData *bData = [NSData dataWithContentsOfFile:[runDir stringByAppendingPathComponent:@"memory_backfill_run.json"]];
    id bArr = bData ? [NSJSONSerialization JSONObjectWithData:bData options:0 error:nil] : nil;
    if ([bArr isKindOfClass:[NSArray class]] && [(NSArray *)bArr count]) {
        NSArray *b = (NSArray *)bArr;
        NSRange rg = b.count > 15 ? NSMakeRange(b.count - 15, 15) : NSMakeRange(0, b.count);
        for (NSInteger i = b.count - 1; i >= 0 && i >= rg.location; i--) {
            NSDictionary *r = b[i];
            NSString *errDesc = [r[@"err"] isKindOfClass:[NSString class]] ? r[@"err"] : @"";
            NSString *errTag = errDesc.length ? [NSString stringWithFormat:@"（%@）", errDesc] : @"";
            [out appendFormat:@"  · %@ 处理%d/%d 喂=%@ 候选=%@ 增=%@ 替=%@ 更=%@ %lldms %@\n",
             [self fmtTs:[r[@"ts"] doubleValue]],
             (int)[r[@"done"] intValue], (int)[r[@"total"] intValue],
             [r[@"fed"] description] ?: @"?", [r[@"cands"] description] ?: @"?",
             [r[@"added"] description] ?: @"0", [r[@"superseded"] description] ?: @"0",
             [r[@"updated"] description] ?: @"0",
             (long long)[r[@"ms"] longLongValue],
             errTag];
        }
    } else {
        [out appendString:@"  （无回填记录：还没跑过重新提取）\n"];
    }

    // 4) 关键 selector 在 runtime 方法表里是否可见（静态确认 A 级方法仍在）
    [out appendString:@"\n[关键 selector 探测]\n"];
    for (NSString *selName in @[@"GetMsgByCreateTime:FromID:FromCreateTime:Limit:LeftCount:",
                                 @"GetMsgLocalID:from:to:limit:lastEndTime:lastLocalID:",
                                 @"GetLastMsgCreateTime:",
                                 @"GetMsgByCreateTime:FromID:FromCreateTime:ToCreateTime:Limit:LeftCount:"]) {
        BOOL found = [self selectorInMethodTable:selName];
        [out appendFormat:@"  %@ %@\n", found ? @"✓" : @"✗", selName];
    }

    // P3：时间语义 + 查询理解 + 混合检索 诊断
    [out appendString:@"\n[P3 时间语义 / 查询理解 / 检索]\n"];
    // 用一个代表性会话（有历史最多的）跑一遍查询理解 + 检索，打印结果
    JGPTMemoryStore *store2 = [JGPTMemoryStore shared];
    NSArray *notes = [store2 allNotes];
    NSString *probeChat = nil;
    for (JGPTMemoryNote *n in notes) {
        NSInteger c = [self storedCountFor:n.wxid];
        if (c > 0 && (!probeChat || c > [self storedCountFor:probeChat])) probeChat = n.wxid;
    }
    if (probeChat) {
        JGPTSearchIndex *idx = [[JGPTSearchIndex alloc] initWithChatID:probeChat];
        NSDictionary *diag = [idx diagnostics];
        [out appendFormat:@"  检索会话=%@ %@\n", probeChat, [diag description]];
        // 查询理解示例（规则模式，基准=现在）
        JGPTQueryUnderstanding *u = [JGPTQueryUnderstandingBuilder understandRule:@"昨天聊了什么"
                                                                     referenceTime:[[NSDate date] timeIntervalSince1970]
                                                                          timezone:@"Asia/Shanghai"];
        [out appendFormat:@"  查询理解示例（‘昨天聊了什么’）intent=%@ 相对词=%@ 时间=%@ 歧义=%@\n",
         u.queryIntent, u.rawRelativeTime ?: @"-", u.timeRange.displayString,
         u.ambiguity.count ? [u.ambiguity description] : @"无"];
    } else {
        [out appendString:@"  （无可检索会话：库里还没有历史）\n"];
    }
    [out appendString:@"\n（把本段连同上方「微信方法表」一起复制发回，用于坐实游标语义 / selector / P3 检索）"];
    return out;
}

// 诊断文本里带的版本标记，方便对账是哪次构建跑的
// 诊断文本里带的版本标记，方便对账是哪次构建跑的。
// 与 control / JGPTAboutVC 的 kAboutVersion 保持一致；bump 版本时记得同步这里。
+ (NSString *)versionTag {
    return @"2.11.0";
}

+ (NSString *)fmtTs:(double)ts {
    if (ts <= 0) return @"-";
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"MM-dd HH:mm";
    return [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}

// 在 CMessageMgr（及常见消息管理类）的 runtime 方法表里查某个 selector 是否存在
+ (BOOL)selectorInMethodTable:(NSString *)selName {
    SEL sel = NSSelectorFromString(selName);
    NSArray *classes = @[@"CMessageMgr", @"CMessageMgr2", @"CMsgMgr", @"MMMsgMgr"];
    for (NSString *cn in classes) {
        Class c = NSClassFromString(cn);
        if (!c) continue;
        unsigned int n = 0;
        Method *ms = class_copyMethodList(c, &n);
        if (!ms) continue;
        for (unsigned int i = 0; i < n; i++) {
            if (method_getName(ms[i]) == sel) { free(ms); return YES; }
        }
        free(ms);
    }
    return NO;
}

@end
