#import "JGPTMemoryBackfill.h"
#import "JGPTMemoryStore.h"
#import "JGPTMemoryExtractor.h"
#import "JGPTMemoryResolver.h"
#import "JGPTConfig.h"
#import "JGPTCommon.h"
#import "JGPTWeChat.h"

// 每批最多消息条数（初始 200；Token 预算超时会进一步拆小）
static const NSInteger kDefaultBatchSize = 200;
// 单批 Token 估算上限（粗略：中文 1 字≈1.5 token；超出就拆批，不硬顶总历史条数）
static const NSInteger kDefaultTokenBudget = 12000;
// 回填运行日志：每批记「喂了几条 / 模型返回几个候选 / 分类型 op / 实际新增 / 耗时ms / 累计added」，
// 落 memory_backfill_run.json，供诊断判断“到底是模型没跑、返回空、还是全归并成替代”。
static NSString * const kBackfillRunFile = @"memory_backfill_run.json";
static void XMLogBackfillRun(NSString *chat, NSInteger done, NSInteger total,
                             NSInteger fedCount, NSInteger candidates,
                             NSDictionary *counts, int32_t elapsedMs, BOOL finished, BOOL cancelled, NSString *errDesc) {
    @try {
        NSString *dir = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
        [[NSFileManager defaultManager] createDirectoryAtPath:dir withIntermediateDirectories:YES attributes:nil error:nil];
        NSString *path = [dir stringByAppendingPathComponent:kBackfillRunFile];
        NSMutableArray *arr = [NSMutableArray array];
        NSData *old = [NSData dataWithContentsOfFile:path];
        if (old.length) { id p = [NSJSONSerialization JSONObjectWithData:old options:0 error:nil]; if ([p isKindOfClass:[NSArray class]]) [arr setArray:p]; }
        [arr insertObject:@{
            @"chat": chat ?: @"", @"ts": @((long)[[NSDate date] timeIntervalSince1970]),
            @"done": @(done), @"total": @(total),
            @"fed": @(fedCount), @"cands": @(candidates),
            @"added": counts[@"added"] ?: @0, @"updated": counts[@"updated"] ?: @0,
            @"superseded": counts[@"superseded"] ?: @0, @"disputed": counts[@"disputed"] ?: @0,
            @"ms": @(elapsedMs), @"finished": finished ? @1 : @0, @"cancelled": cancelled ? @1 : @0,
            @"err": errDesc ?: @"",
        } atIndex:0];
        if (arr.count > 400) [arr setArray:[arr subarrayWithRange:NSMakeRange(0, 400)]];
        NSData *out = [NSJSONSerialization dataWithJSONObject:arr options:0 error:nil];
        [out writeToFile:path atomically:YES];
    } @catch (__unused NSException *e) {}
}

// 手动回填的水位文件（与自动提取的节流状态完全独立，互不覆盖）
static NSString * const kBackfillFile = @"memory_backfill.json";

static NSInteger XMTokenEstimate(NSString *s) {
    if (!s.length) return 0;
    return (NSInteger)(s.length * 1.5);
}
static NSInteger XMBatchTokenEstimate(NSArray *msgs) {
    NSInteger t = 0;
    for (NSDictionary *m in msgs) t += XMTokenEstimate(JGPTString(m[@"content"])) + 4;
    return t;
}
// 暂停/取消控制位（跨线程，@synchronized 保护）
static NSMutableDictionary *XMPausedCtl(void) {
    static NSMutableDictionary *m; static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}
static NSMutableDictionary *XMCancelCtl(void) {
    static NSMutableDictionary *m; static dispatch_once_t t;
    dispatch_once(&t, ^{ m = [NSMutableDictionary dictionary]; });
    return m;
}
static BOOL XMCtlBool(NSMutableDictionary *ctl, NSString *k) {
    @synchronized (ctl) {
        id v = ctl[k];
        return [v isKindOfClass:[NSNumber class]] && [(NSNumber *)v boolValue];
    }
}
static void XMCtlSet(NSMutableDictionary *ctl, NSString *k, BOOL on) {
    @synchronized (ctl) {
        if (on) ctl[k] = @YES;
        else [ctl removeObjectForKey:k];
    }
}

@interface JGPTMemoryBackfill ()
@property (nonatomic) BOOL waterUnreadable;
@property (nonatomic, strong) NSMutableDictionary *water;   // chat -> {state, cursor}
@property (nonatomic, strong) NSMutableSet *automaticRunning;
@property (nonatomic, strong) NSMutableDictionary *automaticProgress;
@property (nonatomic, strong) NSMutableDictionary *running; // chat -> ctrl token
@property (nonatomic, strong) NSRecursiveLock *lock;
// 2.10.7：每任务运行统计（ETA / token 累计 / 日期范围）
@property (nonatomic, strong) NSMutableDictionary *taskStart;   // chat -> NSNumber(epoch1970)
@property (nonatomic, strong) NSMutableDictionary *taskTokens;  // chat -> 累计 token 估算
@property (nonatomic, strong) NSMutableDictionary *taskAvgMs;   // chat -> 已完成批平均耗时(ms)
@property (nonatomic, strong) NSMutableDictionary *taskBatches; // chat -> 已完成批数
@end

// 水位绑定有序来源身份，而不是仅凭数组下标。旧水位缺少证据时暂停，不跳过历史。
static NSArray *XMPrefixKeys(NSArray *raw, NSInteger cursor) {
    if (cursor < 0 || cursor > (NSInteger)raw.count) return nil;
    NSMutableArray *keys = [NSMutableArray arrayWithCapacity:cursor];
    for (NSInteger i = 0; i < cursor; i++) {
        NSDictionary *entry = raw[i];
        NSString *key = entry[@"messageKey"];
        if (![key isKindOfClass:[NSString class]] || !key.length) return nil;
        [keys addObject:@[entry[@"accountID"] ?: @"", key]];
    }
    return keys;
}

@implementation JGPTMemoryBackfill

+ (instancetype)shared {
    static JGPTMemoryBackfill *s; static dispatch_once_t once;
    dispatch_once(&once, ^{ s = [[JGPTMemoryBackfill alloc] init]; });
    return s;
}

+ (NSMutableDictionary *)initialCounts {
    return [NSMutableDictionary dictionaryWithObjectsAndKeys:
            @0, @"added", @0, @"updated", @0, @"superseded", @0, @"disputed", @0, @"skipped", nil];
}

- (instancetype)init {
    if (self = [super init]) {
        _lock = [[NSRecursiveLock alloc] init];
        _running = [NSMutableDictionary dictionary];
        _automaticRunning=[NSMutableSet set]; _automaticProgress=[NSMutableDictionary dictionary];
        _taskStart=[NSMutableDictionary dictionary]; _taskTokens=[NSMutableDictionary dictionary]; _taskAvgMs=[NSMutableDictionary dictionary]; _taskBatches=[NSMutableDictionary dictionary];
        _water = [[self loadWater] mutableCopy] ?: [NSMutableDictionary dictionary];
    }
    return self;
}

- (NSString *)dir {
    NSString *base = [NSHomeDirectory() stringByAppendingPathComponent:@"Library/Application Support/WeChatAIAnalysis"];
    [[NSFileManager defaultManager] createDirectoryAtPath:base withIntermediateDirectories:YES attributes:nil error:nil];
    return base;
}
- (NSDictionary *)loadWater {
    NSString *path = [[self dir] stringByAppendingPathComponent:kBackfillFile];
    NSError *error = nil;
    NSData *data = [NSData dataWithContentsOfFile:path options:0 error:&error];
    if (!data && [error.domain isEqual:NSCocoaErrorDomain] && error.code == NSFileReadNoSuchFileError) return @{};
    id root = data.length ? [NSJSONSerialization JSONObjectWithData:data options:0 error:nil] : nil;
    BOOL valid = [root isKindOfClass:NSDictionary.class];
    if (valid) for (NSString *chat in root) if (![root[chat] isKindOfClass:NSDictionary.class]) { valid = NO; break; }
    if (!valid) { self.waterUnreadable = YES; return @{}; }
    return root;
}
- (BOOL)persistWater {
    if (self.waterUnreadable) return NO;
    NSData *d = [NSJSONSerialization dataWithJSONObject:self.water options:0 error:nil];
    return d && [d writeToFile:[[self dir] stringByAppendingPathComponent:kBackfillFile] atomically:YES];
}

// 自动进度只在完整落库后保存；独立于手动游标，避免两条链路相互覆盖。
- (NSDictionary *)automaticProgressForChat:(NSString *)chat {
    if (!chat.length) return @{};
    [self.lock lock]; NSDictionary *info = [self.automaticProgress[chat] copy] ?: @{}; [self.lock unlock]; return info;
}
- (void)recordAutomaticProgress:(NSString *)chat state:(NSString *)state detail:(NSString *)detail done:(NSInteger)done total:(NSInteger)total batch:(NSInteger)batch {
    if (!chat.length) return;
    [self.lock lock]; self.automaticProgress[chat] = @{@"state":state, @"detail":detail ?: @"", @"done":@(done), @"total":@(total), @"batch":@(batch)}; [self.lock unlock];
}
- (void)extractNextAutomaticBatchForChat:(NSString *)chat {
    if (!chat.length) return;
    JGPTConfig *config=JGPTConfig.shared; JGPTRequestGuard guard=[config externalGuardForChat:chat memory:YES];
    if (!guard() || ![config isAIConnected:chat]) {
        NSString *reason = [JGPTMemoryStore.shared historyHasUnverifiedAccountForChat:chat account:[JGPTWeChat.shared selfWxid]] ? @"旧聊天记录的账号归属无法验证，已保留原记录并暂停 AI 整理。" : @"接入授权、模型接口或插件设置已变更，请检查设置。";
        [self recordAutomaticProgress:chat state:@"blocked" detail:reason done:0 total:0 batch:0]; return;
    }
    [self.lock lock];
    if (self.running[chat] || [self.automaticRunning containsObject:chat]) { [self.lock unlock]; return; }
    id saved=self.water[chat][@"automaticProcessed"];
    if (self.waterUnreadable || (saved && ![saved isKindOfClass:NSArray.class])) {
        [self recordAutomaticProgress:chat state:@"error" detail:@"记忆进度文件无法读取，已停止整理以保护现有数据。" done:0 total:0 batch:0]; [self.lock unlock]; return;
    }
    NSArray *priorIds=[saved copy] ?: @[]; [self.automaticRunning addObject:chat]; [self.lock unlock];
    JGPTMemoryStore *store=JGPTMemoryStore.shared;
    NSArray *history=[store historyFor:chat]; NSSet *processed=[NSSet setWithArray:priorIds];
    NSInteger done=0, total=history.count;
    for (NSDictionary *entry in history) { NSString *identity=[JGPTMemoryStore extractionIdentityForEntry:entry]; if (identity && [processed containsObject:identity]) done++; }
    NSDictionary *batch=[JGPTMemoryStore nextExtractionBatch:history processed:processed maxMessages:40 characterBudget:16000];
    NSArray *slice=batch[@"entries"], *identities=batch[@"identities"];
    if (!slice.count) {
        [self.lock lock]; [self.automaticRunning removeObject:chat];
        [self recordAutomaticProgress:chat state:batch ? @"complete" : @"blocked" detail:batch ? (total ? @"当前已同步的聊天均已整理，等待新消息。" : @"暂时没有可整理的本地聊天。") : @"聊天原文标识不可靠或单条消息超过预算，已暂停整理。" done:done total:total batch:0];
        [self.lock unlock]; return;
    }
    [self recordAutomaticProgress:chat state:@"extracting" detail:@"正在等待 AI 分析并写入本批记忆…" done:done total:total batch:slice.count];
    NSArray *existing=[store activeItemsForChatID:chat];
    [JGPTMemoryExtractor extractFromTranscript:slice chatID:chat existing:existing guard:guard completion:^(NSArray *candidates,NSError *error) {
        dispatch_async(dispatch_get_main_queue(), ^{
            BOOL committed=NO; BOOL authorized=guard() && [config isAIConnected:chat];
            if (!error && authorized) {
                NSMutableArray *ops=[NSMutableArray array]; BOOL valid=YES;
                for (NSDictionary *entry in slice) {
                    NSArray *matches=[store historyEntriesForMessageKeys:@[entry[@"messageKey"]] chat:chat];
                    if (matches.count!=1 || ![[JGPTMemoryStore extractionIdentityForEntry:entry] isEqual:[JGPTMemoryStore extractionIdentityForEntry:matches.firstObject]]) { valid=NO; break; }
                }
                if (valid) {
                    NSArray *current=[store itemsForChatID:chat];
                    [ops addObjectsFromArray:[JGPTMemoryResolver resolveCandidates:candidates relatedMemories:current]];
                    committed=[store applyMemoryOps:ops resultsOut:nil];
                }
            }
            [self.lock lock];
            if (committed) {
                NSDictionary *prior=self.water[chat]; NSMutableDictionary *updated=[prior mutableCopy] ?: [NSMutableDictionary dictionary];
                NSMutableOrderedSet *all=[NSMutableOrderedSet orderedSetWithArray:priorIds]; [all addObjectsFromArray:identities];
                updated[@"automaticProcessed"]=all.array; updated[@"automaticUpdatedAt"]=@(NSDate.date.timeIntervalSince1970); self.water[chat]=updated;
                if (![self persistWater]) { self.water[chat]=prior; committed=NO; JGPTLog(@"[长期记忆] 自动进度写入失败，下次安全重放"); }
            }
            if (committed) {
                NSInteger advanced=done+(NSInteger)identities.count;
                [self recordAutomaticProgress:chat state:advanced>=total ? @"complete" : @"waiting" detail:advanced>=total ? @"当前批次已保存，继续等待新消息。" : @"本批已保存，等待下一批自动整理。" done:advanced total:total batch:0];
            } else {
                NSString *detail = !authorized ? @"授权已变更，未提交本批记忆。" : error ? [NSString stringWithFormat:@"AI 整理失败：%@",error.localizedDescription ?: @"未知错误"] : @"原文发生变化或记忆、进度写入失败，本批未确认，稍后重试。";
                [self recordAutomaticProgress:chat state:@"error" detail:detail done:done total:total batch:0];
            }
            [self.automaticRunning removeObject:chat]; [self.lock unlock];
        });
    }];
}

- (NSTimeInterval)automaticUpdatedAtForChat:(NSString *)chat {
    [self.lock lock]; NSTimeInterval time = [self.water[chat][@"automaticUpdatedAt"] doubleValue]; [self.lock unlock]; return time;
}

#pragma mark - 查询

- (JGPTBackfillState)stateForChat:(NSString *)chat {
    [self.lock lock];
    JGPTBackfillState s = (JGPTBackfillState)[(id)self.water[chat][@"state"] integerValue];
    BOOL running = (self.running[chat] != nil);
    [self.lock unlock];
    if (!running && s == JGPTBackfillStateRunning) s = JGPTBackfillStatePaused; // 异常退出后归一
    return s;
}

// 游标：0-based 下标 = 下一条待处理消息在 history 数组里的位置（断点续跑锚点）
- (NSInteger)cursorForChat:(NSString *)chat {
    [self.lock lock];
    NSInteger c = [(id)self.water[chat][@"cursor"] integerValue];
    [self.lock unlock];
    return c;
}

- (NSInteger)batchesDoneForChat:(NSString *)chat {
    return [self cursorForChat:chat];
}

- (NSInteger)totalBatchesForChat:(NSString *)chat {
    return (NSInteger)[[JGPTMemoryStore shared] historyFor:chat].count;
}

#pragma mark - 启动 / 暂停 / 取消

- (void)startForChat:(NSString *)chat
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion {
    [self startForChat:chat batchSize:kDefaultBatchSize tokenBudget:kDefaultTokenBudget
              progress:progressBlock completion:completion];
}

- (void)startForChat:(NSString *)chat
            batchSize:(NSInteger)batchSize
           tokenBudget:(NSInteger)tokenBudget
              progress:(JGPTBackfillBatchBlock)progressBlock
            completion:(JGPTBackfillFinishBlock)completion {
    NSMutableDictionary *zc = [JGPTMemoryBackfill initialCounts];
    if (!chat.length) { if (completion) completion(chat, zc, YES, NO, nil); return; }
    if (![JGPTConfig shared].memoryEnabled) {
        if (completion) completion(chat, zc, YES, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:1
             userInfo:@{NSLocalizedDescriptionKey:@"记忆开关未开启"}]);
        return;
    }
    JGPTRequestGuard guard = [JGPTConfig.shared externalGuardForChat:chat memory:YES];
    if (!guard()) {
        if (completion) completion(chat, zc, YES, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:3
             userInfo:@{NSLocalizedDescriptionKey:@"记忆提取未获明确外发授权或不在白名单"}]);
        return;
    }
    [self.lock lock];
    if (self.running[chat] || [self.automaticRunning containsObject:chat]) {
        [self.lock unlock];
        if (completion) completion(chat, zc, NO, NO,
            [NSError errorWithDomain:@"JGPTBackfill" code:2
             userInfo:@{NSLocalizedDescriptionKey:@"该会话已有回填任务在跑"}]);
        return;
    }
    NSObject *ctrl = [NSObject new];
    self.running[chat] = ctrl;
    XMCtlSet(XMPausedCtl(), chat, NO);
    XMCtlSet(XMCancelCtl(), chat, NO);
    NSDictionary *priorWater = self.water[chat];
    NSMutableDictionary *runningWater = [priorWater mutableCopy] ?: [NSMutableDictionary dictionary];
    runningWater[@"state"] = @(JGPTBackfillStateRunning);
    runningWater[@"cursor"] = @([self cursorForChat:chat]);
    self.water[chat] = runningWater;
    if (![self persistWater]) {
        self.water[chat] = priorWater; [self.running removeObjectForKey:chat];
        [self.lock unlock];
        if (completion) completion(chat, zc, NO, NO, [NSError errorWithDomain:@"JGPTBackfill" code:5 userInfo:@{NSLocalizedDescriptionKey:@"回填水位不可写，未启动任务"}]);
        return;
    }
    [self.lock unlock];

    NSInteger bs = batchSize > 0 ? batchSize : kDefaultBatchSize;
    NSInteger tb = tokenBudget > 0 ? tokenBudget : kDefaultTokenBudget;
    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    [store resortHistoryFor:chat];
    NSArray *raw = [store historyFor:chat];
    NSInteger total = (NSInteger)raw.count;
    NSInteger startCursor = [self cursorForChat:chat];
    NSMutableDictionary *counts = [JGPTMemoryBackfill initialCounts];
    NSArray *prefix = XMPrefixKeys(raw, startCursor);
    if (startCursor > 0 && (!prefix || ![prefix isEqual:priorWater[@"prefixKeys"]])) {
        [self finishLoop:chat ctrl:ctrl done:startCursor total:total finished:NO cancelled:NO
                   error:[NSError errorWithDomain:@"JGPTBackfill" code:6 userInfo:@{NSLocalizedDescriptionKey:@"历史顺序或旧水位来源不可验证，已暂停；可明确选择从头重新提取"}]
                  counts:counts progress:progressBlock completion:completion];
        return;
    }
    // 2.10.7：从头全量时重置本任务运行统计；续跑保留累计
    if (startCursor == 0) {
        [self.lock lock];
        self.taskStart[chat] = @([[NSDate date] timeIntervalSince1970]);
        self.taskTokens[chat] = @0;
        self.taskAvgMs[chat] = @0;
        self.taskBatches[chat] = @0;
        [self.lock unlock];
    }

    dispatch_async(dispatch_get_global_queue(DISPATCH_QUEUE_PRIORITY_DEFAULT, 0), ^{
        if (startCursor >= total) {
            [self finishLoop:chat ctrl:ctrl done:total total:total
                    finished:YES cancelled:NO error:nil counts:counts
                    progress:progressBlock completion:completion];
            return;
        }
        [self runBatchForChat:chat ctrl:ctrl guard:guard raw:raw cursor:startCursor total:total
                   batchSize:bs tokenBudget:tb counts:counts
                   progress:progressBlock completion:completion];
    });
}

- (void)pauseForChat:(NSString *)chat {
    XMCtlSet(XMPausedCtl(), chat, YES);
}

- (void)cancelForChat:(NSString *)chat {
    XMCtlSet(XMCancelCtl(), chat, YES);
    XMCtlSet(XMPausedCtl(), chat, NO);
}

- (void)resetCursorForChat:(NSString *)chat {
    [self.lock lock];
    NSDictionary *prior = self.water[chat];
    NSMutableDictionary *reset=[prior mutableCopy] ?: [NSMutableDictionary dictionary];
    reset[@"state"]=@(JGPTBackfillStateIdle); reset[@"cursor"]=@0; [reset removeObjectForKey:@"prefixKeys"]; self.water[chat]=reset;
    if (![self persistWater]) self.water[chat] = prior;
    [self.lock unlock];
}

#pragma mark - 批处理 / 收尾（内部方法，header 不暴露）

// 处理“下一批”：从 cursor 取一批，按 Token 预算拆小，提取 -> Resolver -> 分类型落库 -> 推进 -> 递归。
// 只有成功处理（含合法空结果）才推进 cursor；模型报错停在原地（可续跑）。
// 2.10.7：把本批 + 累计统计拼成一份「详细步骤」字典（供进度条 / 明细行）。
+ (NSString *)fmtDate:(int32_t)ts {
    if (ts <= 0) return @"-";
    NSDateFormatter *df = [NSDateFormatter new];
    df.dateFormat = @"M月d日";
    return [df stringFromDate:[NSDate dateWithTimeIntervalSince1970:ts]];
}
- (NSDictionary *)buildProgressInfo:(NSString *)chat
                             cursor:(NSInteger)cursor
                              total:(NSInteger)total
                           batchSize:(NSInteger)actualBatch
                        dateFrom:(int32_t)dateFrom
                         dateTo:(int32_t)dateTo
                      batchTokens:(NSInteger)batchTokens
                          counts:(NSMutableDictionary *)counts {
    [self.lock lock];
    double start = [(id)self.taskStart[chat] doubleValue];
    double now = [NSDate timeIntervalSinceReferenceDate];
    (void)start; // start 是 1970 epoch
    double elapsedMs = now * 1000.0 - start * 1000.0;
    NSInteger totalTokens = [(id)self.taskTokens[chat] integerValue] + batchTokens;
    NSInteger batches = [(id)self.taskBatches[chat] integerValue] + 1;
    double avgMs = [(id)self.taskAvgMs[chat] doubleValue];
    [self.lock unlock];

    int32_t remainMs = -1;
    if (batches > 0 && cursor < total && avgMs > 0) {
        // 按已完成批平均耗时 × 剩余批数 外推
        double remainBatches = (double)(total - cursor) / MAX(1.0, (double)actualBatch);
        remainMs = (int32_t)(remainBatches * avgMs);
    }
    NSDictionary *info = @{
        @"done": @(cursor), @"total": @(total), @"batchSize": @(actualBatch),
        @"dateFrom": @(dateFrom), @"dateTo": @(dateTo),
        @"dateFromStr": [JGPTMemoryBackfill fmtDate:dateFrom],
        @"dateToStr": [JGPTMemoryBackfill fmtDate:dateTo],
        @"batchTokens": @(batchTokens), @"totalTokens": @(totalTokens),
        @"elapsedMs": @((int32_t)elapsedMs), @"etaMs": @(remainMs),
        @"counts": counts,
    };
    return info;
}

- (void)runBatchForChat:(NSString *)chat
                   ctrl:(NSObject *)ctrl
                  guard:(JGPTRequestGuard)guard
                    raw:(NSArray *)raw
                 cursor:(NSInteger)cursor
                  total:(NSInteger)total
               batchSize:(NSInteger)batchSize
              tokenBudget:(NSInteger)tokenBudget
                 counts:(NSMutableDictionary *)counts
                 progress:(JGPTBackfillBatchBlock)progressBlock
               completion:(JGPTBackfillFinishBlock)completion {
    if (!guard()) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:NO error:[NSError errorWithDomain:@"JGPTAuthorization" code:1 userInfo:@{NSLocalizedDescriptionKey:@"授权已变更，回填已停止"}] counts:counts progress:progressBlock completion:completion];
        return;
    }
    if (XMCtlBool(XMCancelCtl(), chat)) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:YES error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    if (XMCtlBool(XMPausedCtl(), chat)) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    if (cursor >= total) {
        [self finishLoop:chat ctrl:ctrl done:total total:total finished:YES cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }
    NSInteger end = MIN(total, cursor + batchSize);
    while (end - cursor > 1) {
        if (XMBatchTokenEstimate([raw subarrayWithRange:NSMakeRange(cursor, end - cursor)]) <= tokenBudget) break;
        end = cursor + (end - cursor) / 2;
    }
    NSArray *slice = [raw subarrayWithRange:NSMakeRange(cursor, end - cursor)];
    if (!slice.count) {
        [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:(cursor >= total) cancelled:NO error:nil counts:counts
                  progress:progressBlock completion:completion];
        return;
    }

    JGPTMemoryStore *store = [JGPTMemoryStore shared];
    NSArray *existing = [store activeItemsForChatID:chat];
    // 本批时间范围 + token 估算（供进度条明细行展示）
    int32_t sliceMinT = 0, sliceMaxT = 0;
    for (NSDictionary *m in slice) {
        int32_t t = (int32_t)JGPTDouble(m[@"timestamp"]);
        if (t > 0) {
            if (sliceMinT == 0 || t < sliceMinT) sliceMinT = t;
            if (t > sliceMaxT) sliceMaxT = t;
        }
    }
    NSInteger batchTokens = XMBatchTokenEstimate(slice);
    double batchStartEpoch = [[NSDate date] timeIntervalSince1970];
    [JGPTMemoryExtractor extractFromTranscript:slice chatID:chat existing:existing guard:guard
                                     completion:^(NSArray *candidates, NSError *error) {
        if (error) {
            XMLogBackfillRun(chat, cursor, total, (NSInteger)slice.count, 0, counts, 0, NO, NO,
                             error.localizedDescription ?: @"模型调用失败");
            [self finishLoop:chat ctrl:ctrl done:cursor total:total
                    finished:NO cancelled:NO error:error counts:counts
                    progress:progressBlock completion:completion];
            return;
        }
        NSArray *ops=[JGPTMemoryResolver resolveCandidates:candidates relatedMemories:[store itemsForChatID:chat]];
        dispatch_async(dispatch_get_main_queue(), ^{
            // 分类型计数：单条校验失败只跳过该条、不拖累整批；累计进 counts 实时回传
            NSMutableDictionary *batch = [NSMutableDictionary dictionary];
            BOOL allowed = guard() && !XMCtlBool(XMCancelCtl(), chat) && !XMCtlBool(XMPausedCtl(), chat);
            BOOL committed = allowed && (!ops.count || [store applyMemoryOps:ops resultsOut:batch]);
            for (NSString *k in @[@"added", @"updated", @"superseded", @"disputed", @"skipped"]) {
                counts[k] = @([counts[k] integerValue] + [batch[k] integerValue]);
            }
            if (!committed) {
                [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:XMCtlBool(XMCancelCtl(), chat) error:[NSError errorWithDomain:@"JGPTBackfill" code:4 userInfo:@{NSLocalizedDescriptionKey:allowed ? @"记忆批次未完整提交，停止推进水位" : @"回填已停止或授权变更"}] counts:counts progress:progressBlock completion:completion];
                return;
            }
            // 诊断：每批落一条运行记录（喂了几条 / 候选数 / 分类型 / 耗时）
            int32_t batchMs = (int32_t)([[NSDate date] timeIntervalSince1970] - batchStartEpoch) * 1000;
            XMLogBackfillRun(chat, end, total, (NSInteger)slice.count, (NSInteger)candidates.count,
                             counts, batchMs, (end >= total), NO, nil);
            // 2.10.7：更新运行统计（token 累计 / 平均耗时 / 批数）
            [self.lock lock];
            self.taskTokens[chat] = @([(id)self.taskTokens[chat] integerValue] + batchTokens);
            self.taskBatches[chat] = @([(id)self.taskBatches[chat] integerValue] + 1);
            // 平均耗时：只统计真调了模型的批次（batchMs > 0），避免被 0ms 批拉低
            NSInteger doneB = [(id)self.taskBatches[chat] integerValue];
            if (batchMs > 0) {
                double prevAvg = [(id)self.taskAvgMs[chat] doubleValue];
                NSInteger prevN = doneB - 1;
                double newAvg = (prevN > 0) ? (prevAvg * prevN + batchMs) / (double)doneB : (double)batchMs;
                self.taskAvgMs[chat] = @(newAvg);
            }
            [self.lock unlock];

            if (![self recordProgress:chat cursor:end raw:raw state:JGPTBackfillStateRunning]) {
                [self finishLoop:chat ctrl:ctrl done:cursor total:total finished:NO cancelled:NO error:[NSError errorWithDomain:@"JGPTBackfill" code:5 userInfo:@{NSLocalizedDescriptionKey:@"记忆已提交，但水位写入失败；停止任务，需安全重放"}] counts:counts progress:progressBlock completion:completion];
                return;
            }
            // 2.10.7：回传「详细步骤」进度信息（进度条 + 日期/token/剩余时间）
            if (progressBlock) {
                NSDictionary *info = [self buildProgressInfo:chat cursor:end total:total
                                                    batchSize:(NSInteger)slice.count
                                                     dateFrom:sliceMinT dateTo:sliceMaxT
                                                  batchTokens:batchTokens counts:counts];
                progressBlock(chat, info);
            }
            if (end >= total) {
                [self finishLoop:chat ctrl:ctrl done:total total:total
                        finished:YES cancelled:NO error:nil counts:counts
                        progress:progressBlock completion:completion];
            } else {
                [self runBatchForChat:chat ctrl:ctrl guard:guard raw:raw cursor:end total:total
                       batchSize:batchSize tokenBudget:tokenBudget counts:counts
                       progress:progressBlock completion:completion];
            }
        });
    }];
}

- (BOOL)recordProgress:(NSString *)chat cursor:(NSInteger)cursor raw:(NSArray *)raw state:(JGPTBackfillState)state {
    NSArray *prefix = XMPrefixKeys(raw, cursor);
    if (!prefix) return NO;
    [self.lock lock]; NSDictionary *prior = self.water[chat];
    NSMutableDictionary *updated=[prior mutableCopy] ?: [NSMutableDictionary dictionary];
    updated[@"state"]=@(state); updated[@"cursor"]=@(cursor); updated[@"prefixKeys"]=prefix; self.water[chat]=updated;
    BOOL saved = [self persistWater];
    if (!saved) self.water[chat] = prior;
    [self.lock unlock]; return saved;
}

- (void)finishLoop:(NSString *)chat
              ctrl:(NSObject *)ctrl
              done:(NSInteger)done
             total:(NSInteger)total
          finished:(BOOL)finished
         cancelled:(BOOL)cancelled
             error:(NSError *)error
            counts:(NSDictionary *)counts
          progress:(JGPTBackfillBatchBlock)progressBlock
        completion:(JGPTBackfillFinishBlock)completion {
    JGPTBackfillState final = finished ? JGPTBackfillStateIdle
                              : (cancelled ? JGPTBackfillStateCancelled : JGPTBackfillStatePaused);
    [self.lock lock];
    [self.running removeObjectForKey:chat];
    NSDictionary *prior = self.water[chat];
    NSMutableDictionary *finalWater = [prior mutableCopy] ?: [NSMutableDictionary dictionary];
    finalWater[@"state"] = @(final);
    // 只有 recordProgress 成功才可以推进已持久化的水位。
    done = [self cursorForChat:chat];
    finalWater[@"cursor"] = @(done);
    self.water[chat] = finalWater;
    if (![self persistWater]) {
        self.water[chat] = prior; finished = NO; done = [self cursorForChat:chat];
        if (!error) error = [NSError errorWithDomain:@"JGPTBackfill" code:5 userInfo:@{NSLocalizedDescriptionKey:@"回填结束状态未保存"}];
    }
    XMCtlSet(XMCancelCtl(), chat, NO);
    XMCtlSet(XMPausedCtl(), chat, NO);
    [self.lock unlock];
    if (completion) {
        // 收尾也回传一份最终进度信息（done==total，eta=0）
        NSDictionary *info = [self buildProgressInfo:chat cursor:done total:total
                                              batchSize:0 dateFrom:0 dateTo:0
                                           batchTokens:0 counts:(NSMutableDictionary *)counts];
        if (finished || cancelled) {
            NSMutableDictionary *m = [info mutableCopy];
            m[@"etaMs"] = @0;
            info = m;
        }
        dispatch_async(dispatch_get_main_queue(), ^{
            completion(chat, info, finished, cancelled, error);
        });
    }
}

@end
